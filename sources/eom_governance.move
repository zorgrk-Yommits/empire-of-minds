// EOM Governance Module -- Layer 2
// NFT-gated proposal and voting system.
// Vote weight = NFT count * BASE_WEIGHT + staked_cosmo / COSMO_DIVISOR
// Passed proposals are executed on-chain: treasury withdrawals, parameter changes, agent control.
// Kahless holds a 24-hour veto window after any proposal passes.
module eom::eom_governance {

    use std::signer;
    use std::vector;
    use std::bcs;
    use supra_framework::account;
    use supra_framework::event;
    use supra_framework::timestamp;
    use aptos_std::smart_table::{Self, SmartTable};
    use aptos_std::table::{Self, Table};
    use eom::eom_nft;
    use eom::eom_treasury;

    // -------------------------------------------------------------------------
    // Error codes (range 1100-1199)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1100;                // caller is not @eom admin
    const E_ALREADY_INITIALIZED: u64 = 1101;      // init_module already ran
    const E_NOT_EMPIRE_SHARE_HOLDER: u64 = 1102;  // must own at least one Empire Share
    const E_PROPOSAL_NOT_FOUND: u64 = 1103;       // proposal_id does not exist
    const E_ALREADY_VOTED: u64 = 1104;            // caller already voted on this proposal
    const E_VOTE_PERIOD_ENDED: u64 = 1105;        // voting window has closed
    const E_VOTE_PERIOD_ACTIVE: u64 = 1106;       // cannot finalize while voting is open
    const E_PROPOSAL_NOT_PASSED: u64 = 1107;      // proposal must have status PASSED to execute
    const E_PROPOSAL_ALREADY_EXECUTED: u64 = 1108; // proposal was already executed
    const E_VETO_WINDOW_EXPIRED: u64 = 1109;      // 24h veto window has passed
    const E_NO_VETO_POWER: u64 = 1110;            // caller does not hold KahlessVetoCap
    const E_INVALID_PROPOSAL_TYPE: u64 = 1111;    // unknown proposal type
    const E_ZERO_VOTING_WEIGHT: u64 = 1112;       // caller has no voting weight
    const E_CAP_ALREADY_ISSUED: u64 = 1113;       // KahlessVetoCap already issued
    const E_PROPOSAL_NOT_ACTIVE: u64 = 1114;      // proposal is not in ACTIVE status

    // -------------------------------------------------------------------------
    // Proposal status constants
    // -------------------------------------------------------------------------

    const STATUS_PENDING: u8  = 0; // just created, voting not yet started
    const STATUS_ACTIVE: u8   = 1; // voting window open
    const STATUS_PASSED: u8   = 2; // quorum met + majority for, veto window open
    const STATUS_FAILED: u8   = 3; // did not meet quorum or majority, or vetoed
    const STATUS_EXECUTED: u8 = 4; // passed + executed on-chain

    // -------------------------------------------------------------------------
    // Proposal type constants
    // -------------------------------------------------------------------------

    const TYPE_PARAM_CHANGE: u8       = 0; // update a module parameter
    const TYPE_TREASURY_WITHDRAW: u8  = 1; // withdraw funds from treasury
    const TYPE_AGENT_CONTROL: u8      = 2; // enable or disable an NFA agent
    const TYPE_SIGNAL_ACCESS: u8      = 3; // update oracle fee or pair access

    // -------------------------------------------------------------------------
    // Governance parameters
    // -------------------------------------------------------------------------

    const NFT_BASE_WEIGHT: u64    = 1000;        // voting weight per Empire Share NFT
    const COSMO_WEIGHT_DIVISOR: u64 = 1_000_000; // 1M staked COSMO = 1 weight unit
    const DEFAULT_VOTE_DURATION: u64  = 259200;  // 72 hours in seconds
    const VETO_WINDOW_DURATION: u64   = 86400;   // 24 hours in seconds

    const TREASURY_SEED: vector<u8> = b"eom_governance_signer_v1";

    // -------------------------------------------------------------------------
    // Capability: Kahless veto power
    // Defined here and issued to agent_kahless during its initialize() call.
    // -------------------------------------------------------------------------

    struct KahlessVetoCap has store {}

    struct VetoCapRegistry has key {
        issued: bool,
    }

    // -------------------------------------------------------------------------
    // Proposal payload -- typed fields per proposal type
    // -------------------------------------------------------------------------

    struct ProposalPayload has store, drop {
        // TYPE_TREASURY_WITHDRAW
        withdraw_recipient: address,
        withdraw_amount: u64,

        // TYPE_PARAM_CHANGE: target_module identifies which module to update
        // 0=nft, 1=treasury, 2=oracle, 3=trading, 4=bridge
        target_module: u8,
        param_key: vector<u8>,   // e.g. b"supra_mint_price", b"holder_fee", b"apy_bps"
        param_value: u64,

        // TYPE_AGENT_CONTROL
        agent_id: u8,
        agent_enabled: bool,
    }

    // -------------------------------------------------------------------------
    // Proposal
    // -------------------------------------------------------------------------

    struct Proposal has store {
        id: u64,
        proposer: address,
        proposal_type: u8,
        title: vector<u8>,
        description_hash: vector<u8>, // IPFS CID or content hash -- not stored on-chain
        payload: ProposalPayload,

        // Voting state
        votes_for: u64,
        votes_against: u64,
        vote_start: u64,
        vote_end: u64,

        // Lifecycle
        status: u8,
        passed_at: u64,         // timestamp when status became PASSED
        executed_at: u64,
    }

    // -------------------------------------------------------------------------
    // Core governance state
    // -------------------------------------------------------------------------

    struct GovernanceConfig has key {
        // Resource account signer capability -- used to call treasury::governance_withdraw
        resource_signer_cap: account::SignerCapability,
        resource_addr: address,

        // Voting parameters (updatable via param_change proposal)
        vote_duration_secs: u64,
        quorum_weight: u64,      // minimum total weight required for a valid vote
        pass_threshold_bps: u64, // e.g. 5100 = 51% majority required
    }

    struct ProposalStore has key {
        proposals: SmartTable<u64, Proposal>,
        next_id: u64,
    }

    // Vote records keyed by bcs(proposal_id) ++ bcs(voter_addr) for O(1) lookup
    struct VoteLedger has key {
        votes: Table<vector<u8>, bool>, // key -> has_voted (weight stored in proposal totals)
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct ProposalCreatedEvent has drop, store {
        proposal_id: u64,
        proposer: address,
        proposal_type: u8,
        title: vector<u8>,
        vote_start: u64,
        vote_end: u64,
        timestamp: u64,
    }

    #[event]
    struct VoteCastEvent has drop, store {
        proposal_id: u64,
        voter: address,
        weight: u64,
        vote_for: bool,
        timestamp: u64,
    }

    #[event]
    struct ProposalFinalizedEvent has drop, store {
        proposal_id: u64,
        status: u8,       // PASSED or FAILED
        votes_for: u64,
        votes_against: u64,
        timestamp: u64,
    }

    #[event]
    struct ProposalExecutedEvent has drop, store {
        proposal_id: u64,
        proposal_type: u8,
        executor: address,
        timestamp: u64,
    }

    #[event]
    struct ProposalVetoedEvent has drop, store {
        proposal_id: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization -- runs automatically on first publish
    // -------------------------------------------------------------------------

    fun init_module(admin: &signer) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);

        // Create governance resource account for signing treasury withdrawals
        let (gov_signer, signer_cap) = account::create_resource_account(admin, TREASURY_SEED);

        move_to(admin, GovernanceConfig {
            resource_signer_cap: signer_cap,
            resource_addr: signer::address_of(&gov_signer),
            vote_duration_secs: DEFAULT_VOTE_DURATION,
            quorum_weight: 10000,        // require at least 10 NFTs worth of weight
            pass_threshold_bps: 5100,    // 51% majority
        });

        move_to(admin, ProposalStore {
            proposals: smart_table::new<u64, Proposal>(),
            next_id: 1,
        });

        move_to(admin, VoteLedger {
            votes: table::new<vector<u8>, bool>(),
        });

        move_to(admin, VetoCapRegistry { issued: false });
    }

    // -------------------------------------------------------------------------
    // Admin configuration
    // -------------------------------------------------------------------------

    // Return the governance resource address (used by treasury, oracle in phase 4)
    #[view]
    public fun get_resource_addr(): address acquires GovernanceConfig {
        borrow_global<GovernanceConfig>(@eom).resource_addr
    }

    // Update vote duration (governance can update itself via param_change)
    public entry fun set_vote_duration(admin: &signer, secs: u64) acquires GovernanceConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<GovernanceConfig>(@eom).vote_duration_secs = secs;
    }

    // Update quorum and pass threshold
    public entry fun set_quorum_params(
        admin: &signer,
        quorum_weight: u64,
        pass_threshold_bps: u64,
    ) acquires GovernanceConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<GovernanceConfig>(@eom);
        config.quorum_weight       = quorum_weight;
        config.pass_threshold_bps  = pass_threshold_bps;
    }

    // -------------------------------------------------------------------------
    // Capability issuance
    // -------------------------------------------------------------------------

    // Issued once to agent_kahless during its initialize() call
    public fun issue_kahless_veto_cap(admin: &signer): KahlessVetoCap acquires VetoCapRegistry {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let registry = borrow_global_mut<VetoCapRegistry>(@eom);
        assert!(!registry.issued, E_CAP_ALREADY_ISSUED);
        registry.issued = true;
        KahlessVetoCap {}
    }

    // -------------------------------------------------------------------------
    // Proposal creation
    // -------------------------------------------------------------------------

    // Any Empire Share holder can create a proposal.
    // share_obj_addr: one of the caller's Empire Share object addresses (proves eligibility).
    public entry fun create_proposal(
        proposer: &signer,
        share_obj_addr: address,
        proposal_type: u8,
        title: vector<u8>,
        description_hash: vector<u8>,
        // Treasury withdraw fields
        withdraw_recipient: address,
        withdraw_amount: u64,
        // Param change fields
        target_module: u8,
        param_key: vector<u8>,
        param_value: u64,
        // Agent control fields
        agent_id: u8,
        agent_enabled: bool,
    ) acquires GovernanceConfig, ProposalStore {
        let proposer_addr = signer::address_of(proposer);

        assert!(
            eom_nft::is_empire_share_owner(proposer_addr, share_obj_addr),
            E_NOT_EMPIRE_SHARE_HOLDER
        );
        assert!(
            proposal_type <= TYPE_SIGNAL_ACCESS,
            E_INVALID_PROPOSAL_TYPE
        );

        let config    = borrow_global<GovernanceConfig>(@eom);
        let now       = timestamp::now_seconds();
        let vote_end  = now + config.vote_duration_secs;

        let store = borrow_global_mut<ProposalStore>(@eom);
        let id    = store.next_id;
        store.next_id = store.next_id + 1;

        let payload = ProposalPayload {
            withdraw_recipient,
            withdraw_amount,
            target_module,
            param_key,
            param_value,
            agent_id,
            agent_enabled,
        };

        smart_table::add(&mut store.proposals, id, Proposal {
            id,
            proposer: proposer_addr,
            proposal_type,
            title,
            description_hash,
            payload,
            votes_for: 0,
            votes_against: 0,
            vote_start: now,
            vote_end,
            status: STATUS_ACTIVE,
            passed_at: 0,
            executed_at: 0,
        });

        event::emit(ProposalCreatedEvent {
            proposal_id: id,
            proposer: proposer_addr,
            proposal_type,
            title,
            vote_start: now,
            vote_end,
            timestamp: now,
        });
    }

    // -------------------------------------------------------------------------
    // Voting
    // -------------------------------------------------------------------------

    // Cast a vote on an active proposal.
    // share_obj_addrs: all Empire Share objects the caller owns (weight = count * BASE + staked)
    public entry fun cast_vote(
        voter: &signer,
        proposal_id: u64,
        vote_for: bool,
        share_obj_addrs: vector<address>,
    ) acquires ProposalStore, VoteLedger {
        let voter_addr = signer::address_of(voter);
        let now        = timestamp::now_seconds();

        let store = borrow_global_mut<ProposalStore>(@eom);
        assert!(smart_table::contains(&store.proposals, proposal_id), E_PROPOSAL_NOT_FOUND);

        let proposal = smart_table::borrow_mut(&mut store.proposals, proposal_id);
        assert!(proposal.status == STATUS_ACTIVE, E_PROPOSAL_NOT_ACTIVE);
        assert!(now <= proposal.vote_end, E_VOTE_PERIOD_ENDED);

        // Check for duplicate vote
        let ledger = borrow_global_mut<VoteLedger>(@eom);
        let vote_key = make_vote_key(proposal_id, voter_addr);
        assert!(!table::contains(&ledger.votes, vote_key), E_ALREADY_VOTED);

        // Compute weight from all provided shares
        let weight = compute_vote_weight(voter_addr, &share_obj_addrs);
        assert!(weight > 0, E_ZERO_VOTING_WEIGHT);

        // Record vote
        table::add(&mut ledger.votes, vote_key, true);

        if (vote_for) {
            proposal.votes_for = proposal.votes_for + weight;
        } else {
            proposal.votes_against = proposal.votes_against + weight;
        };

        event::emit(VoteCastEvent {
            proposal_id,
            voter: voter_addr,
            weight,
            vote_for,
            timestamp: now,
        });
    }

    // -------------------------------------------------------------------------
    // Finalization
    // -------------------------------------------------------------------------

    // Finalize a proposal after the voting window closes.
    // Anyone can call this -- it is permissionless.
    public entry fun finalize_proposal(
        _caller: &signer,
        proposal_id: u64,
    ) acquires GovernanceConfig, ProposalStore {
        let now = timestamp::now_seconds();

        let store = borrow_global_mut<ProposalStore>(@eom);
        assert!(smart_table::contains(&store.proposals, proposal_id), E_PROPOSAL_NOT_FOUND);

        let proposal = smart_table::borrow_mut(&mut store.proposals, proposal_id);
        assert!(proposal.status == STATUS_ACTIVE, E_PROPOSAL_NOT_ACTIVE);
        assert!(now > proposal.vote_end, E_VOTE_PERIOD_ACTIVE);

        let config        = borrow_global<GovernanceConfig>(@eom);
        let total_weight  = proposal.votes_for + proposal.votes_against;

        let new_status = if (
            total_weight >= config.quorum_weight &&
            proposal.votes_for * 10000 >= total_weight * config.pass_threshold_bps
        ) {
            STATUS_PASSED
        } else {
            STATUS_FAILED
        };

        proposal.status    = new_status;
        proposal.passed_at = if (new_status == STATUS_PASSED) { now } else { 0 };

        event::emit(ProposalFinalizedEvent {
            proposal_id,
            status: new_status,
            votes_for: proposal.votes_for,
            votes_against: proposal.votes_against,
            timestamp: now,
        });
    }

    // -------------------------------------------------------------------------
    // Execution
    // -------------------------------------------------------------------------

    // Execute a passed proposal after the veto window expires.
    // Anyone may call once the veto window (24h after passing) has passed.
    public entry fun execute_proposal(
        executor: &signer,
        proposal_id: u64,
    ) acquires GovernanceConfig, ProposalStore {
        let executor_addr = signer::address_of(executor);
        let now           = timestamp::now_seconds();

        // Phase 1: Create gov signer from config -- borrow released at block end.
        // account::create_signer_with_capability returns a value (not a reference),
        // so the GovernanceConfig borrow is fully released after this block.
        let gov_signer = {
            let config = borrow_global<GovernanceConfig>(@eom);
            account::create_signer_with_capability(&config.resource_signer_cap)
        };

        // Phase 2: Validate proposal and copy payload values -- borrow released at block end.
        let (proposal_type, withdraw_recipient, withdraw_amount,
             target_module, param_key, param_value) = {
            let store = borrow_global_mut<ProposalStore>(@eom);
            assert!(smart_table::contains(&store.proposals, proposal_id), E_PROPOSAL_NOT_FOUND);
            let proposal = smart_table::borrow_mut(&mut store.proposals, proposal_id);

            assert!(proposal.status == STATUS_PASSED, E_PROPOSAL_NOT_PASSED);
            assert!(!is_executed(proposal), E_PROPOSAL_ALREADY_EXECUTED);
            assert!(now >= proposal.passed_at + VETO_WINDOW_DURATION, E_VETO_WINDOW_EXPIRED);

            // Mark executed before releasing borrow
            proposal.status      = STATUS_EXECUTED;
            proposal.executed_at = now;

            // Copy payload values so borrow can be released
            (
                proposal.proposal_type,
                proposal.payload.withdraw_recipient,
                proposal.payload.withdraw_amount,
                proposal.payload.target_module,
                proposal.payload.param_key,
                proposal.payload.param_value,
            )
        };
        // All borrows to ProposalStore and GovernanceConfig are now released.

        // Phase 3: Execute side effects with no live borrows.
        if (proposal_type == TYPE_TREASURY_WITHDRAW) {
            eom_treasury::governance_withdraw(&gov_signer, withdraw_recipient, withdraw_amount);
        } else if (proposal_type == TYPE_PARAM_CHANGE) {
            // GovernanceConfig is free to acquire again inside execute_param_change
            execute_param_change(target_module, &param_key, param_value);
        };
        // TYPE_AGENT_CONTROL and TYPE_SIGNAL_ACCESS applied by agent_gov_architect
        // which queries proposal data via view functions and applies changes itself.

        event::emit(ProposalExecutedEvent {
            proposal_id,
            proposal_type,
            executor: executor_addr,
            timestamp: now,
        });
    }

    // -------------------------------------------------------------------------
    // Kahless veto
    // -------------------------------------------------------------------------

    // Veto a passed proposal within the 24-hour window.
    // Only callable by the holder of KahlessVetoCap (agent_kahless).
    public fun veto_proposal(
        _cap: &KahlessVetoCap,
        proposal_id: u64,
    ) acquires ProposalStore {
        let now   = timestamp::now_seconds();
        let store = borrow_global_mut<ProposalStore>(@eom);

        assert!(smart_table::contains(&store.proposals, proposal_id), E_PROPOSAL_NOT_FOUND);
        let proposal = smart_table::borrow_mut(&mut store.proposals, proposal_id);

        assert!(proposal.status == STATUS_PASSED, E_PROPOSAL_NOT_PASSED);
        assert!(
            now < proposal.passed_at + VETO_WINDOW_DURATION,
            E_VETO_WINDOW_EXPIRED
        );

        proposal.status = STATUS_FAILED;

        event::emit(ProposalVetoedEvent {
            proposal_id,
            timestamp: now,
        });
    }

    // -------------------------------------------------------------------------
    // Internal: parameter change execution
    // -------------------------------------------------------------------------

    // Dispatch a parameter change to the target module.
    // GovernanceConfig is free to acquire here -- no live borrows from caller.
    fun execute_param_change(
        target_module: u8,
        param_key: &vector<u8>,
        param_value: u64,
    ) acquires GovernanceConfig {
        let admin_signer = {
            let config = borrow_global<GovernanceConfig>(@eom);
            account::create_signer_with_capability(&config.resource_signer_cap)
        };
        // Dispatch: 0=nft, 1=treasury, 2=oracle, 3=trading, 4=bridge
        if (target_module == 1u8) {
            if (*param_key == b"buyback_threshold") {
                eom_treasury::set_buyback_threshold(&admin_signer, param_value);
            };
        };
        // Modules 0, 2, 3, 4 handled by agent_gov_architect using its own capabilities.
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    // Vote key: bcs(proposal_id) ++ bcs(voter_addr)
    fun make_vote_key(proposal_id: u64, voter: address): vector<u8> {
        let key = bcs::to_bytes(&proposal_id);
        let voter_bytes = bcs::to_bytes(&voter);
        vector::append(&mut key, voter_bytes);
        key
    }

    // Compute vote weight from a list of Empire Share objects.
    // Validates that voter owns every share in the list.
    fun compute_vote_weight(voter: address, share_obj_addrs: &vector<address>): u64 {
        let count      = vector::length(share_obj_addrs);
        let nft_weight = (count as u64) * NFT_BASE_WEIGHT;
        let cosmo_weight = 0u64;
        let i = 0u64;
        while (i < (count as u64)) {
            let obj_addr = *vector::borrow(share_obj_addrs, i);
            assert!(eom_nft::is_empire_share_owner(voter, obj_addr), E_NOT_EMPIRE_SHARE_HOLDER);
            let staked = eom_nft::get_staked_cosmo(obj_addr);
            cosmo_weight = cosmo_weight + staked / COSMO_WEIGHT_DIVISOR;
            i = i + 1;
        };
        nft_weight + cosmo_weight
    }

    fun is_executed(proposal: &Proposal): bool {
        proposal.status == STATUS_EXECUTED
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun get_proposal_status(proposal_id: u64): u8 acquires ProposalStore {
        let store = borrow_global<ProposalStore>(@eom);
        assert!(smart_table::contains(&store.proposals, proposal_id), E_PROPOSAL_NOT_FOUND);
        smart_table::borrow(&store.proposals, proposal_id).status
    }

    #[view]
    public fun get_proposal_votes(proposal_id: u64): (u64, u64) acquires ProposalStore {
        let store = borrow_global<ProposalStore>(@eom);
        assert!(smart_table::contains(&store.proposals, proposal_id), E_PROPOSAL_NOT_FOUND);
        let p = smart_table::borrow(&store.proposals, proposal_id);
        (p.votes_for, p.votes_against)
    }

    #[view]
    public fun has_voted(proposal_id: u64, voter: address): bool acquires VoteLedger {
        let key = make_vote_key(proposal_id, voter);
        table::contains(&borrow_global<VoteLedger>(@eom).votes, key)
    }

    #[view]
    public fun get_next_proposal_id(): u64 acquires ProposalStore {
        borrow_global<ProposalStore>(@eom).next_id
    }

    #[view]
    public fun get_governance_params(): (u64, u64, u64) acquires GovernanceConfig {
        let c = borrow_global<GovernanceConfig>(@eom);
        (c.vote_duration_secs, c.quorum_weight, c.pass_threshold_bps)
    }

    #[view]
    public fun is_in_veto_window(proposal_id: u64): bool acquires ProposalStore {
        let store = borrow_global<ProposalStore>(@eom);
        assert!(smart_table::contains(&store.proposals, proposal_id), E_PROPOSAL_NOT_FOUND);
        let p   = smart_table::borrow(&store.proposals, proposal_id);
        let now = timestamp::now_seconds();
        p.status == STATUS_PASSED &&
        now < p.passed_at + VETO_WINDOW_DURATION
    }

    #[view]
    public fun compute_weight_view(
        voter: address,
        share_obj_addrs: vector<address>,
    ): u64 {
        compute_vote_weight(voter, &share_obj_addrs)
    }
}
