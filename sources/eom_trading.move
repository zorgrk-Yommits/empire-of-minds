// EOM Trading Module -- Layer 1 (Atmos DEX Stub)
// Provides the canonical trading interface for all agent modules.
// is_live = false until the Atmos Move SDK is available.
// Agent modules compile and test against the real interface today.
// To activate: call activate_trading() with the Atmos router address.
module eom::eom_trading {

    use std::signer;
    use supra_framework::event;
    use supra_framework::timestamp;
    use eom::eom_nft;

    // -------------------------------------------------------------------------
    // Error codes (range 1500-1599)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1500;               // caller is not @eom admin
    const E_NOT_INITIALIZED: u64 = 1501;         // module not yet initialized
    const E_ALREADY_INITIALIZED: u64 = 1502;     // module already initialized
    const E_NOT_EMPIRE_SHARE_HOLDER: u64 = 1503; // caller does not own an Empire Share
    const E_TRADING_NOT_LIVE: u64 = 1504;        // is_live is false; Atmos SDK not yet wired
    const E_CAP_ALREADY_ISSUED: u64 = 1505;      // capability was already issued to this agent
    const E_INVALID_SWAP_PARAMS: u64 = 1506;     // amount_in is zero or deadline is in the past
    const E_INVALID_LP_PARAMS: u64 = 1507;       // amount_a or amount_b is zero

    // -------------------------------------------------------------------------
    // Capability types
    // Separate types per role -- Liquidator and Liquidity General
    // cannot call each other's functions.
    // Both have drop ability so they can be passed by value through agent calls.
    // -------------------------------------------------------------------------

    // Issued once at init to agent_liquidator -- authorizes execute_swap
    struct LiquidatorCapability has drop, store {}

    // Issued once at init to agent_liquidity_general -- authorizes add/remove liquidity
    struct LiquidityCapability has drop, store {}

    // Tracks which capabilities have been issued (prevents double-issuance)
    struct CapRegistry has key {
        liquidator_issued: bool,
        liquidity_issued: bool,
    }

    // -------------------------------------------------------------------------
    // Swap and liquidity parameter types
    // -------------------------------------------------------------------------

    struct SwapParams has copy, drop {
        token_in: address,
        token_out: address,
        amount_in: u64,
        min_amount_out: u64, // slippage protection
        deadline: u64,       // unix timestamp -- tx reverts if exceeded
    }

    struct LiquidityParams has copy, drop {
        token_a: address,
        token_b: address,
        amount_a: u64,
        amount_b: u64,
        min_lp_out: u64,
        deadline: u64,
    }

    // -------------------------------------------------------------------------
    // Global trading configuration (stored under @eom)
    // -------------------------------------------------------------------------

    struct TradingConfig has key {
        is_live: bool,            // false until Atmos SDK is wired
        atmos_router_addr: address,
        fee_bps: u64,             // protocol fee in basis points (e.g. 30 = 0.3%)
        treasury_addr: address,   // receives protocol fees
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct TradeExecutedEvent has drop, store {
        trader: address,       // agent module resource address
        token_in: address,
        token_out: address,
        amount_in: u64,
        amount_out: u64,       // actual output from Atmos
        timestamp: u64,
    }

    #[event]
    struct LiquidityAddedEvent has drop, store {
        agent: address,
        token_a: address,
        token_b: address,
        amount_a: u64,
        amount_b: u64,
        lp_tokens_received: u64,
        timestamp: u64,
    }

    #[event]
    struct LiquidityRemovedEvent has drop, store {
        agent: address,
        token_a: address,
        token_b: address,
        lp_tokens_burned: u64,
        amount_a_received: u64,
        amount_b_received: u64,
        timestamp: u64,
    }

    #[event]
    struct TradingActivatedEvent has drop, store {
        atmos_router_addr: address,
        timestamp: u64,
    }

    // Emitted in stub mode so off-chain systems can observe intent without real funds
    #[event]
    struct StubTradeEvent has drop, store {
        token_in: address,
        token_out: address,
        amount_in: u64,
        min_amount_out: u64,
        timestamp: u64,
    }

    #[event]
    struct StubLiquidityEvent has drop, store {
        token_a: address,
        token_b: address,
        amount_a: u64,
        amount_b: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization -- runs automatically on first publish
    // -------------------------------------------------------------------------

    fun init_module(admin: &signer) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);

        move_to(admin, TradingConfig {
            is_live: false,
            atmos_router_addr: @eom, // placeholder until activate_trading()
            fee_bps: 30,             // 0.3% default
            treasury_addr: @eom,     // updated in deployment phase 4
        });

        move_to(admin, CapRegistry {
            liquidator_issued: false,
            liquidity_issued: false,
        });
    }

    // -------------------------------------------------------------------------
    // Admin configuration
    // -------------------------------------------------------------------------

    // Set treasury address (deployment phase 4)
    public entry fun set_treasury_addr(admin: &signer, treasury: address) acquires TradingConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<TradingConfig>(@eom).treasury_addr = treasury;
    }

    // Activate live trading once Atmos Move SDK is available.
    // After this call, execute_swap and liquidity functions route to Atmos.
    public entry fun activate_trading(
        admin: &signer,
        atmos_router_addr: address,
    ) acquires TradingConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<TradingConfig>(@eom);
        config.atmos_router_addr = atmos_router_addr;
        config.is_live = true;
        event::emit(TradingActivatedEvent {
            atmos_router_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Update protocol fee (governance can apply via proposal)
    public entry fun set_fee_bps(admin: &signer, fee_bps: u64) acquires TradingConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<TradingConfig>(@eom).fee_bps = fee_bps;
    }

    // -------------------------------------------------------------------------
    // Capability issuance (admin only, one-time per role)
    // Called during deployment phase 2 when agent modules are initialized.
    // -------------------------------------------------------------------------

    public fun issue_liquidator_cap(admin: &signer): LiquidatorCapability acquires CapRegistry {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let registry = borrow_global_mut<CapRegistry>(@eom);
        assert!(!registry.liquidator_issued, E_CAP_ALREADY_ISSUED);
        registry.liquidator_issued = true;
        LiquidatorCapability {}
    }

    public fun issue_liquidity_cap(admin: &signer): LiquidityCapability acquires CapRegistry {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let registry = borrow_global_mut<CapRegistry>(@eom);
        assert!(!registry.liquidity_issued, E_CAP_ALREADY_ISSUED);
        registry.liquidity_issued = true;
        LiquidityCapability {}
    }

    // -------------------------------------------------------------------------
    // Constructor helpers for parameter types
    // Agent modules use these to build params without accessing struct fields directly.
    // -------------------------------------------------------------------------

    public fun new_swap_params(
        token_in: address,
        token_out: address,
        amount_in: u64,
        min_amount_out: u64,
        deadline: u64,
    ): SwapParams {
        SwapParams { token_in, token_out, amount_in, min_amount_out, deadline }
    }

    public fun new_liquidity_params(
        token_a: address,
        token_b: address,
        amount_a: u64,
        amount_b: u64,
        min_lp_out: u64,
        deadline: u64,
    ): LiquidityParams {
        LiquidityParams { token_a, token_b, amount_a, amount_b, min_lp_out, deadline }
    }

    // -------------------------------------------------------------------------
    // Core trading functions
    // All require a valid capability -- only issued agents can call.
    // -------------------------------------------------------------------------

    // Execute a token swap via Atmos DEX.
    // Returns amount_out (actual tokens received).
    // Returns 0 in stub mode -- no funds moved, StubTradeEvent emitted.
    public fun execute_swap(
        _cap: &LiquidatorCapability,
        caller_addr: address,
        params: SwapParams,
    ): u64 acquires TradingConfig {
        let config = borrow_global<TradingConfig>(@eom);

        if (!config.is_live) {
            event::emit(StubTradeEvent {
                token_in: params.token_in,
                token_out: params.token_out,
                amount_in: params.amount_in,
                min_amount_out: params.min_amount_out,
                timestamp: timestamp::now_seconds(),
            });
            return 0
        };

        assert!(params.amount_in > 0, E_INVALID_SWAP_PARAMS);
        assert!(params.deadline >= timestamp::now_seconds(), E_INVALID_SWAP_PARAMS);

        // TODO: Replace with Atmos Move SDK call when available:
        // let amount_out = atmos_router::swap_exact_input(
        //     config.atmos_router_addr,
        //     params.token_in,
        //     params.token_out,
        //     params.amount_in,
        //     params.min_amount_out,
        //     params.deadline,
        // );
        abort E_TRADING_NOT_LIVE
    }

    // Add liquidity to an Atmos pool.
    // Returns lp_tokens_received.
    // Returns 0 in stub mode.
    public fun add_liquidity(
        _cap: &LiquidityCapability,
        caller_addr: address,
        params: LiquidityParams,
    ): u64 acquires TradingConfig {
        let config = borrow_global<TradingConfig>(@eom);

        if (!config.is_live) {
            event::emit(StubLiquidityEvent {
                token_a: params.token_a,
                token_b: params.token_b,
                amount_a: params.amount_a,
                amount_b: params.amount_b,
                timestamp: timestamp::now_seconds(),
            });
            return 0
        };

        assert!(params.amount_a > 0 && params.amount_b > 0, E_INVALID_LP_PARAMS);
        assert!(params.deadline >= timestamp::now_seconds(), E_INVALID_LP_PARAMS);

        // TODO: Replace with Atmos Move SDK call when available:
        // let lp_out = atmos_router::add_liquidity(
        //     config.atmos_router_addr,
        //     params.token_a,
        //     params.token_b,
        //     params.amount_a,
        //     params.amount_b,
        //     params.min_lp_out,
        //     params.deadline,
        // );
        abort E_TRADING_NOT_LIVE
    }

    // Remove liquidity from an Atmos pool.
    // Returns (amount_a_received, amount_b_received).
    // Returns (0, 0) in stub mode.
    public fun remove_liquidity(
        _cap: &LiquidityCapability,
        caller_addr: address,
        token_a: address,
        token_b: address,
        lp_tokens: u64,
        min_a_out: u64,
        min_b_out: u64,
        deadline: u64,
    ): (u64, u64) acquires TradingConfig {
        let config = borrow_global<TradingConfig>(@eom);

        if (!config.is_live) {
            event::emit(StubLiquidityEvent {
                token_a,
                token_b,
                amount_a: lp_tokens,
                amount_b: 0,
                timestamp: timestamp::now_seconds(),
            });
            return (0, 0)
        };

        assert!(lp_tokens > 0, E_INVALID_LP_PARAMS);
        assert!(deadline >= timestamp::now_seconds(), E_INVALID_LP_PARAMS);

        // TODO: Replace with Atmos Move SDK call when available:
        // let (a_out, b_out) = atmos_router::remove_liquidity(
        //     config.atmos_router_addr,
        //     token_a,
        //     token_b,
        //     lp_tokens,
        //     min_a_out,
        //     min_b_out,
        //     deadline,
        // );
        abort E_TRADING_NOT_LIVE
    }

    // Query pool spot price -- read-only, no capability required.
    // Returns 0 in stub mode.
    public fun get_pool_price(
        token_a: address,
        token_b: address,
    ): u128 acquires TradingConfig {
        let config = borrow_global<TradingConfig>(@eom);
        if (!config.is_live) {
            return 0
        };

        // TODO: Replace with Atmos Move SDK call when available:
        // atmos_router::get_spot_price(config.atmos_router_addr, token_a, token_b)
        abort E_TRADING_NOT_LIVE
    }

    // NFT-gated pool price query for Empire Share holders.
    // share_obj_addr: object address of the caller's Empire Share NFT.
    public fun get_pool_price_for_holder(
        caller: address,
        share_obj_addr: address,
        token_a: address,
        token_b: address,
    ): u128 acquires TradingConfig {
        assert!(
            eom_nft::is_empire_share_owner(caller, share_obj_addr),
            E_NOT_EMPIRE_SHARE_HOLDER
        );
        get_pool_price(token_a, token_b)
    }

    // -------------------------------------------------------------------------
    // Event emission helpers (called by agent modules after successful trades)
    // -------------------------------------------------------------------------

    public fun emit_trade_executed(
        _cap: &LiquidatorCapability,
        trader: address,
        token_in: address,
        token_out: address,
        amount_in: u64,
        amount_out: u64,
    ) {
        event::emit(TradeExecutedEvent {
            trader,
            token_in,
            token_out,
            amount_in,
            amount_out,
            timestamp: timestamp::now_seconds(),
        });
    }

    public fun emit_liquidity_added(
        _cap: &LiquidityCapability,
        agent: address,
        token_a: address,
        token_b: address,
        amount_a: u64,
        amount_b: u64,
        lp_tokens_received: u64,
    ) {
        event::emit(LiquidityAddedEvent {
            agent,
            token_a,
            token_b,
            amount_a,
            amount_b,
            lp_tokens_received,
            timestamp: timestamp::now_seconds(),
        });
    }

    public fun emit_liquidity_removed(
        _cap: &LiquidityCapability,
        agent: address,
        token_a: address,
        token_b: address,
        lp_tokens_burned: u64,
        amount_a_received: u64,
        amount_b_received: u64,
    ) {
        event::emit(LiquidityRemovedEvent {
            agent,
            token_a,
            token_b,
            lp_tokens_burned,
            amount_a_received,
            amount_b_received,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_live(): bool acquires TradingConfig {
        borrow_global<TradingConfig>(@eom).is_live
    }

    #[view]
    public fun get_atmos_router(): address acquires TradingConfig {
        borrow_global<TradingConfig>(@eom).atmos_router_addr
    }

    #[view]
    public fun get_fee_bps(): u64 acquires TradingConfig {
        borrow_global<TradingConfig>(@eom).fee_bps
    }

    #[view]
    public fun caps_issued(): (bool, bool) acquires CapRegistry {
        let r = borrow_global<CapRegistry>(@eom);
        (r.liquidator_issued, r.liquidity_issued)
    }
}
