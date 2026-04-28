// Agent Oracle Node -- House of Signal (Agent ID: 3)
// Holds the second AgentOracleCap and exposes public validation functions
// used by Strategist to cross-check ArbitrageSignals against live feeds.
module eom::agent_oracle_node {

    use std::signer;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::timestamp;
    use eom::eom_nft;
    use eom::eom_oracle::{Self, AgentOracleCap};

    const E_NOT_ADMIN: u64 = 1400;
    const E_ALREADY_INITIALIZED: u64 = 1401;
    const E_NOT_INITIALIZED: u64 = 1402;
    const E_AGENT_NFT_NOT_FOUND: u64 = 1403;
    const E_AGENT_NOT_AUTHORIZED: u64 = 1404;

    const AGENT_ID: u8 = 3;

    struct OracleNodeCapability has key {
        agent_nfa_object: address,
        oracle_cap: AgentOracleCap,
        initialized: bool,
    }

    #[event]
    struct OracleNodeInitializedEvent has drop, store {
        nfa_object: address,
        timestamp: u64,
    }

    #[event]
    struct ValidationResultEvent has drop, store {
        pair_index: u32,
        signal_price: u128,
        oracle_price: u128,
        deviation_bps: u64,
        within_tolerance: bool,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization
    // -------------------------------------------------------------------------

    public entry fun initialize(admin: &signer, nfa_obj_addr: address) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<OracleNodeCapability>(@eom), E_ALREADY_INITIALIZED);

        let oracle_cap = eom_oracle::issue_agent_cap(admin);

        move_to(admin, OracleNodeCapability {
            agent_nfa_object: nfa_obj_addr,
            oracle_cap,
            initialized: true,
        });

        event::emit(OracleNodeInitializedEvent {
            nfa_object: nfa_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Public validation functions (called by Strategist -- no cap parameter needed)
    // Oracle Node uses its internally stored cap
    // -------------------------------------------------------------------------

    // Validate that a signal price is within tolerance_bps of the live oracle feed.
    // Returns true if within tolerance.
    public fun validate_signal_price(
        pair_index: u32,
        signal_price: u128,
        tolerance_bps: u64,
    ): bool acquires OracleNodeCapability {
        assert!(exists<OracleNodeCapability>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        let cap  = borrow_global<OracleNodeCapability>(@eom);
        let feed = eom_oracle::get_price_for_agent(&cap.oracle_cap, pair_index);
        let oracle_price = eom_oracle::price_of(&feed);

        if (oracle_price == 0) { return false };

        let deviation_bps = compute_deviation_bps(signal_price, oracle_price);
        let within_tol    = (deviation_bps as u64) <= tolerance_bps;

        event::emit(ValidationResultEvent {
            pair_index,
            signal_price,
            oracle_price,
            deviation_bps: (deviation_bps as u64),
            within_tolerance: within_tol,
            timestamp: timestamp::now_seconds(),
        });

        within_tol
    }

    // Fetch a raw price feed for agent-internal use (called by Strategist)
    public fun get_price(pair_index: u32): (u128, u16, u64) acquires OracleNodeCapability {
        assert!(exists<OracleNodeCapability>(@eom), E_NOT_INITIALIZED);
        let cap  = borrow_global<OracleNodeCapability>(@eom);
        let feed = eom_oracle::get_price_for_agent(&cap.oracle_cap, pair_index);
        (eom_oracle::price_of(&feed), eom_oracle::decimals_of(&feed), eom_oracle::updated_at_of(&feed))
    }

    public fun get_agent_id(): u8 { AGENT_ID }

    // -------------------------------------------------------------------------
    // Internal
    // -------------------------------------------------------------------------

    fun assert_agent_identity() acquires OracleNodeCapability {
        let cap = borrow_global<OracleNodeCapability>(@eom);
        assert!(eom_nft::nfa_agent_exists(cap.agent_nfa_object), E_AGENT_NFT_NOT_FOUND);
        let nfa_obj = object::address_to_object<eom_nft::NFAAgent>(cap.agent_nfa_object);
        assert!(object::owner(nfa_obj) == @eom, E_AGENT_NOT_AUTHORIZED);
    }

    fun compute_deviation_bps(a: u128, b: u128): u128 {
        if (b == 0) { return 10000 };
        let diff = if (a > b) { a - b } else { b - a };
        (diff * 10000) / b
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_initialized(): bool { exists<OracleNodeCapability>(@eom) }
}
