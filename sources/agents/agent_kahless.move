// Agent Kahless -- House of Honor (Agent ID: 1)
// Master controller of the Empire of Minds.
// Holds the KahlessVetoCap from eom_governance, granting the 24-hour veto power
// over any passed governance proposal. Acts as the final sovereignty check.
module eom::agent_kahless {

    use std::signer;
    use std::vector;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::timestamp;
    use eom::eom_nft;
    use eom::eom_governance::{Self, KahlessVetoCap};

    // -------------------------------------------------------------------------
    // Error codes (range 1400-1499, shared across agents)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1400;             // caller is not @eom
    const E_ALREADY_INITIALIZED: u64 = 1401;  // initialize already called
    const E_NOT_INITIALIZED: u64 = 1402;      // initialize not yet called
    const E_AGENT_NFT_NOT_FOUND: u64 = 1403;  // NFA NFT does not exist at stored address
    const E_AGENT_NOT_AUTHORIZED: u64 = 1404; // NFT owner is not @eom
    const E_VETO_WINDOW_EXPIRED: u64 = 1416;  // 24-hour veto window has already closed
    const E_ALREADY_VETOED: u64 = 1417;       // proposal was already vetoed or executed

    const AGENT_ID: u8 = 1;

    // -------------------------------------------------------------------------
    // Agent capability (stored under @eom)
    // Holds the one-time KahlessVetoCap issued by eom_governance.
    // -------------------------------------------------------------------------

    struct KahlessAgentCap has key {
        agent_nfa_object: address,
        veto_cap: KahlessVetoCap,  // issued once by eom_governance::issue_kahless_veto_cap
        initialized: bool,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct KahlessInitializedEvent has drop, store {
        nfa_object: address,
        timestamp: u64,
    }

    #[event]
    struct VetoExercisedEvent has drop, store {
        proposal_id: u64,
        vetoed_by: address,
        timestamp: u64,
    }

    #[event]
    struct VetoBatchEvent has drop, store {
        proposals_vetoed: u64,
        proposals_skipped: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization (deployment Phase 2)
    // -------------------------------------------------------------------------

    // Must be called AFTER eom_governance::init_module has run
    // (it's already run automatically on publish).
    public entry fun initialize(admin: &signer, nfa_obj_addr: address) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<KahlessAgentCap>(@eom), E_ALREADY_INITIALIZED);

        // Claim the one-time veto capability from governance
        let veto_cap = eom_governance::issue_kahless_veto_cap(admin);

        move_to(admin, KahlessAgentCap {
            agent_nfa_object: nfa_obj_addr,
            veto_cap,
            initialized: true,
        });

        event::emit(KahlessInitializedEvent {
            nfa_object: nfa_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Veto entry points
    // -------------------------------------------------------------------------

    // Exercise the 24-hour veto on a single passed proposal.
    // Must be called within 24h of the proposal reaching PASSED status.
    // Only @eom admin can call -- representing the Kahless sovereignty decision.
    public entry fun exercise_veto(
        admin: &signer,
        proposal_id: u64,
    ) acquires KahlessAgentCap {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(exists<KahlessAgentCap>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        // Verify the veto window is still open before attempting
        assert!(eom_governance::is_in_veto_window(proposal_id), E_VETO_WINDOW_EXPIRED);

        let cap = borrow_global<KahlessAgentCap>(@eom);
        eom_governance::veto_proposal(&cap.veto_cap, proposal_id);

        event::emit(VetoExercisedEvent {
            proposal_id,
            vetoed_by: signer::address_of(admin),
            timestamp: timestamp::now_seconds(),
        });
    }

    // Veto multiple proposals in one transaction.
    // Proposals where the veto window has expired are silently skipped.
    public entry fun exercise_veto_batch(
        admin: &signer,
        proposal_ids: vector<u64>,
    ) acquires KahlessAgentCap {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(exists<KahlessAgentCap>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        let len     = vector::length(&proposal_ids);
        let vetoed  = 0u64;
        let skipped = 0u64;
        let i       = 0u64;
        let now     = timestamp::now_seconds();

        while (i < len) {
            let proposal_id = *vector::borrow(&proposal_ids, i);

            if (eom_governance::is_in_veto_window(proposal_id)) {
                let cap = borrow_global<KahlessAgentCap>(@eom);
                eom_governance::veto_proposal(&cap.veto_cap, proposal_id);
                vetoed = vetoed + 1;

                event::emit(VetoExercisedEvent {
                    proposal_id,
                    vetoed_by: signer::address_of(admin),
                    timestamp: now,
                });
            } else {
                skipped = skipped + 1;
            };
            i = i + 1;
        };

        event::emit(VetoBatchEvent {
            proposals_vetoed: vetoed,
            proposals_skipped: skipped,
            timestamp: now,
        });
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    fun assert_agent_identity() acquires KahlessAgentCap {
        let cap = borrow_global<KahlessAgentCap>(@eom);
        assert!(eom_nft::nfa_agent_exists(cap.agent_nfa_object), E_AGENT_NFT_NOT_FOUND);
        let nfa_obj = object::address_to_object<eom_nft::NFAAgent>(cap.agent_nfa_object);
        assert!(object::owner(nfa_obj) == @eom, E_AGENT_NOT_AUTHORIZED);
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_initialized(): bool { exists<KahlessAgentCap>(@eom) }
}
