// Agent Liquidity General -- House of Abundance (Agent ID: 5)
// Manages LP positions on the Atmos DEX.
// Holds the one-time LiquidityCapability from eom_trading.
// All liquidity operations are stubs until the Atmos Move SDK ships.
module eom::agent_liquidity_general {

    use std::signer;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::timestamp;
    use eom::eom_nft;
    use eom::eom_trading::{Self, LiquidityCapability};

    // -------------------------------------------------------------------------
    // Error codes (range 1400-1499, shared across agents)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1400;             // caller is not @eom
    const E_ALREADY_INITIALIZED: u64 = 1401;  // initialize already called
    const E_NOT_INITIALIZED: u64 = 1402;      // initialize not yet called
    const E_AGENT_NFT_NOT_FOUND: u64 = 1403;  // NFA NFT does not exist at stored address
    const E_AGENT_NOT_AUTHORIZED: u64 = 1404; // NFT owner is not @eom
    const E_ZERO_AMOUNT: u64 = 1413;          // amount_a or amount_b is zero

    const AGENT_ID: u8 = 5;

    // -------------------------------------------------------------------------
    // Agent capability (stored under @eom)
    // -------------------------------------------------------------------------

    struct LiquidityAgentCap has key {
        agent_nfa_object: address,
        liquidity_cap: LiquidityCapability, // gate for eom_trading::add/remove_liquidity
        initialized: bool,
    }

    // Tracks active LP positions (stub -- object addresses from Atmos when live)
    struct LPRegistry has key {
        positions_count: u64,   // number of active LP positions managed
        total_lp_value: u64,    // approximate total LP value in SUPRA Quants (stub: 0)
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct LiquidityGeneralInitializedEvent has drop, store {
        nfa_object: address,
        timestamp: u64,
    }

    #[event]
    struct AddLiquidityAttemptEvent has drop, store {
        token_a: address,
        token_b: address,
        amount_a: u64,
        amount_b: u64,
        lp_tokens_out: u64,  // 0 in stub mode
        is_stub: bool,
        timestamp: u64,
    }

    #[event]
    struct RemoveLiquidityAttemptEvent has drop, store {
        token_a: address,
        token_b: address,
        lp_tokens_in: u64,
        amount_a_out: u64,   // 0 in stub mode
        amount_b_out: u64,   // 0 in stub mode
        is_stub: bool,
        timestamp: u64,
    }

    #[event]
    struct LiquidityHeartbeatEvent has drop, store {
        positions_count: u64,
        total_lp_value: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization (deployment Phase 2)
    // -------------------------------------------------------------------------

    public entry fun initialize(admin: &signer, nfa_obj_addr: address) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<LiquidityAgentCap>(@eom), E_ALREADY_INITIALIZED);

        let liquidity_cap = eom_trading::issue_liquidity_cap(admin);

        move_to(admin, LiquidityAgentCap {
            agent_nfa_object: nfa_obj_addr,
            liquidity_cap,
            initialized: true,
        });

        move_to(admin, LPRegistry {
            positions_count: 0,
            total_lp_value: 0,
        });

        event::emit(LiquidityGeneralInitializedEvent {
            nfa_object: nfa_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // LP management entry functions
    // -------------------------------------------------------------------------

    // Add liquidity to an Atmos pool.
    // Returns 0 in stub mode; emits AddLiquidityAttemptEvent regardless.
    public entry fun add_liquidity(
        admin: &signer,
        token_a: address,
        token_b: address,
        amount_a: u64,
        amount_b: u64,
        min_lp_out: u64,
        deadline: u64,
    ) acquires LiquidityAgentCap, LPRegistry {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(exists<LiquidityAgentCap>(@eom), E_NOT_INITIALIZED);
        assert!(amount_a > 0 && amount_b > 0, E_ZERO_AMOUNT);
        assert_agent_identity();

        let params = eom_trading::new_liquidity_params(
            token_a, token_b, amount_a, amount_b, min_lp_out, deadline,
        );

        let cap        = borrow_global<LiquidityAgentCap>(@eom);
        let lp_out  = eom_trading::add_liquidity(&cap.liquidity_cap, @eom, params);
        let is_stub = lp_out == 0;

        if (!is_stub) {
            let reg = borrow_global_mut<LPRegistry>(@eom);
            reg.positions_count = reg.positions_count + 1;
        };

        event::emit(AddLiquidityAttemptEvent {
            token_a, token_b, amount_a, amount_b,
            lp_tokens_out: lp_out,
            is_stub,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Remove liquidity from an Atmos pool.
    // Returns (0, 0) in stub mode.
    public entry fun remove_liquidity(
        admin: &signer,
        token_a: address,
        token_b: address,
        lp_tokens: u64,
        min_a_out: u64,
        min_b_out: u64,
        deadline: u64,
    ) acquires LiquidityAgentCap, LPRegistry {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(exists<LiquidityAgentCap>(@eom), E_NOT_INITIALIZED);
        assert!(lp_tokens > 0, E_ZERO_AMOUNT);
        assert_agent_identity();

        let cap = borrow_global<LiquidityAgentCap>(@eom);
        let (a_out, b_out) = eom_trading::remove_liquidity(
            &cap.liquidity_cap, @eom,
            token_a, token_b, lp_tokens, min_a_out, min_b_out, deadline,
        );
        let is_stub = a_out == 0 && b_out == 0;

        if (!is_stub) {
            let reg = borrow_global_mut<LPRegistry>(@eom);
            if (reg.positions_count > 0) {
                reg.positions_count = reg.positions_count - 1;
            };
        };

        event::emit(RemoveLiquidityAttemptEvent {
            token_a, token_b,
            lp_tokens_in: lp_tokens,
            amount_a_out: a_out,
            amount_b_out: b_out,
            is_stub,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Supra Automation entry -- heartbeat, emits LP portfolio status
    // -------------------------------------------------------------------------

    public entry fun lp_heartbeat_automated(
        automation_signer: &signer,
    ) acquires LiquidityAgentCap, LPRegistry {
        assert!(signer::address_of(automation_signer) == @eom, E_NOT_ADMIN);
        assert!(exists<LiquidityAgentCap>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        let reg = borrow_global<LPRegistry>(@eom);
        event::emit(LiquidityHeartbeatEvent {
            positions_count: reg.positions_count,
            total_lp_value: reg.total_lp_value,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    fun assert_agent_identity() acquires LiquidityAgentCap {
        let cap = borrow_global<LiquidityAgentCap>(@eom);
        assert!(eom_nft::nfa_agent_exists(cap.agent_nfa_object), E_AGENT_NFT_NOT_FOUND);
        let nfa_obj = object::address_to_object<eom_nft::NFAAgent>(cap.agent_nfa_object);
        assert!(object::owner(nfa_obj) == @eom, E_AGENT_NOT_AUTHORIZED);
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_initialized(): bool { exists<LiquidityAgentCap>(@eom) }

    #[view]
    public fun get_lp_stats(): (u64, u64) acquires LPRegistry {
        let reg = borrow_global<LPRegistry>(@eom);
        (reg.positions_count, reg.total_lp_value)
    }
}
