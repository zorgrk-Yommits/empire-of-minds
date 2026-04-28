// Agent Gov Architect -- House of Design (Agent ID: 7)
// Executes passed governance proposals once the 24-hour Kahless veto window expires.
// Acts as the trusted executor between governance pass and on-chain execution.
module eom::agent_gov_architect {

    use std::signer;
    use std::vector;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::timestamp;
    use eom::eom_nft;
    use eom::eom_governance;

    // -------------------------------------------------------------------------
    // Error codes (range 1400-1499, shared across agents)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1400;              // caller is not @eom
    const E_ALREADY_INITIALIZED: u64 = 1401;   // initialize already called
    const E_NOT_INITIALIZED: u64 = 1402;       // initialize not yet called
    const E_AGENT_NFT_NOT_FOUND: u64 = 1403;   // NFA NFT does not exist at stored address
    const E_AGENT_NOT_AUTHORIZED: u64 = 1404;  // NFT owner is not @eom
    const E_PROPOSAL_NOT_READY: u64 = 1414;    // proposal not in PASSED status or veto window still open
    const E_VETO_STILL_ACTIVE: u64 = 1415;     // 24-hour Kahless veto window has not expired yet

    // Governance proposal status constants (mirrored from eom_governance)
    const STATUS_PASSED: u8 = 2;

    const AGENT_ID: u8 = 7;

    // -------------------------------------------------------------------------
    // Agent capability (stored under @eom)
    // -------------------------------------------------------------------------

    struct GovArchitectCap has key {
        agent_nfa_object: address,
        initialized: bool,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct GovArchitectInitializedEvent has drop, store {
        nfa_object: address,
        timestamp: u64,
    }

    #[event]
    struct ProposalExecutionAttemptEvent has drop, store {
        proposal_id: u64,
        success: bool,
        timestamp: u64,
    }

    #[event]
    struct BatchExecutionCycleEvent has drop, store {
        proposals_executed: u64,
        proposals_skipped: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization (deployment Phase 2)
    // -------------------------------------------------------------------------

    public entry fun initialize(admin: &signer, nfa_obj_addr: address) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<GovArchitectCap>(@eom), E_ALREADY_INITIALIZED);

        move_to(admin, GovArchitectCap {
            agent_nfa_object: nfa_obj_addr,
            initialized: true,
        });

        event::emit(GovArchitectInitializedEvent {
            nfa_object: nfa_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Proposal execution
    // -------------------------------------------------------------------------

    // Execute a single passed proposal after the veto window expires.
    // admin signer is forwarded to eom_governance::execute_proposal as the executor.
    // Caller (admin) is responsible for checking that the proposal is ready.
    public entry fun execute_ready_proposal(
        admin: &signer,
        proposal_id: u64,
    ) acquires GovArchitectCap {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(exists<GovArchitectCap>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        // Verify proposal is in PASSED status
        let status = eom_governance::get_proposal_status(proposal_id);
        assert!(status == STATUS_PASSED, E_PROPOSAL_NOT_READY);

        // Verify veto window has expired (is_in_veto_window returns true while window is open)
        assert!(!eom_governance::is_in_veto_window(proposal_id), E_VETO_STILL_ACTIVE);

        eom_governance::execute_proposal(admin, proposal_id);

        event::emit(ProposalExecutionAttemptEvent {
            proposal_id,
            success: true,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Execute a batch of ready proposals in one transaction.
    // Any individual proposal that fails its readiness check is silently skipped.
    public entry fun execute_batch(
        admin: &signer,
        proposal_ids: vector<u64>,
    ) acquires GovArchitectCap {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(exists<GovArchitectCap>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        let len       = vector::length(&proposal_ids);
        let executed  = 0u64;
        let skipped   = 0u64;
        let i         = 0u64;
        let now       = timestamp::now_seconds();

        while (i < len) {
            let proposal_id = *vector::borrow(&proposal_ids, i);
            let status      = eom_governance::get_proposal_status(proposal_id);
            let in_veto     = eom_governance::is_in_veto_window(proposal_id);

            if (status == STATUS_PASSED && !in_veto) {
                eom_governance::execute_proposal(admin, proposal_id);
                executed = executed + 1;
                event::emit(ProposalExecutionAttemptEvent {
                    proposal_id,
                    success: true,
                    timestamp: now,
                });
            } else {
                skipped = skipped + 1;
                event::emit(ProposalExecutionAttemptEvent {
                    proposal_id,
                    success: false,
                    timestamp: now,
                });
            };
            i = i + 1;
        };

        event::emit(BatchExecutionCycleEvent {
            proposals_executed: executed,
            proposals_skipped: skipped,
            timestamp: now,
        });
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    fun assert_agent_identity() acquires GovArchitectCap {
        let cap = borrow_global<GovArchitectCap>(@eom);
        assert!(eom_nft::nfa_agent_exists(cap.agent_nfa_object), E_AGENT_NFT_NOT_FOUND);
        let nfa_obj = object::address_to_object<eom_nft::NFAAgent>(cap.agent_nfa_object);
        assert!(object::owner(nfa_obj) == @eom, E_AGENT_NOT_AUTHORIZED);
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_initialized(): bool { exists<GovArchitectCap>(@eom) }
}
