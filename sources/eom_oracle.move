// EOM Oracle Module -- Layer 1
// Wraps the Supra Pull Oracle and adds two-tier access control:
//   Tier 1 -- Empire Share holders: pay a SUPRA fee per query, receive price data
//   Tier 2 -- Agent modules: free queries via AgentOracleCap (no fee)
// All pair indices must be explicitly enabled by admin before they can be queried.
module eom::eom_oracle {

    use std::signer;
    use std::vector;
    use supra_framework::account;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::event;
    use supra_framework::timestamp;
    use aptos_std::smart_table::{Self, SmartTable};
    use supra_oracle::supra_oracle_storage;
    use eom::eom_nft;

    // -------------------------------------------------------------------------
    // Error codes (range 1300-1399)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1300;                // caller is not @eom admin
    const E_NOT_INITIALIZED: u64 = 1301;          // module not yet initialized
    const E_ALREADY_INITIALIZED: u64 = 1302;      // init_module already ran
    const E_PAIR_NOT_ENABLED: u64 = 1303;         // pair_index not in authorized list
    const E_NOT_EMPIRE_SHARE_HOLDER: u64 = 1304;  // caller does not own an Empire Share
    const E_CAP_ALREADY_ISSUED: u64 = 1305;       // AgentOracleCap already issued
    const E_ZERO_FEE: u64 = 1306;                 // query fee must be > 0 to prevent spam
    const E_BATCH_TOO_LARGE: u64 = 1307;          // batch query exceeds max allowed pairs

    // -------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------

    const MAX_BATCH_PAIRS: u64 = 20;  // gas safety cap on batch queries

    // -------------------------------------------------------------------------
    // Capability type
    // Issued once to agent_oracle_node for free, unrestricted price queries.
    // has store so it can be held in the agent module's key resource.
    // -------------------------------------------------------------------------

    struct AgentOracleCap has store {}

    struct CapRegistry has key {
        issued_count: u64,
        max_count: u64,   // 2: oracle_node + arbiter
    }

    // -------------------------------------------------------------------------
    // Return type for a single price feed
    // -------------------------------------------------------------------------

    struct PriceFeed has copy, drop {
        pair_index: u32,
        price: u128,
        decimals: u16,
        round: u64,
        updated_at: u64,
    }

    // -------------------------------------------------------------------------
    // Global configuration (stored under @eom)
    // -------------------------------------------------------------------------

    struct OracleConfig has key {
        // Pair whitelist: pair_index (u32) -> enabled
        authorized_pairs: SmartTable<u32, bool>,

        // Well-known pair indices (set at init, updatable)
        supra_usdt_pair: u32,   // SUPRA/USDT -- 0 on Supra testnet
        btc_usdt_pair: u32,     // BTC/USDT   -- 1 on Supra testnet
        eth_usdt_pair: u32,     // ETH/USDT   -- 2 on Supra testnet

        // Fee for Empire Share holders (in SUPRA Quants per query)
        // Agents query for free via AgentOracleCap
        holder_fee_supra: u64,

        // Revenue destination
        treasury_addr: address,

        // Lifetime query counters
        total_holder_queries: u64,
        total_agent_queries: u64,
        total_fees_collected: u64,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct HolderQueryEvent has drop, store {
        caller: address,
        share_obj_addr: address,
        pair_index: u32,
        price: u128,
        fee_paid: u64,
        timestamp: u64,
    }

    #[event]
    struct AgentQueryEvent has drop, store {
        pair_index: u32,
        price: u128,
        timestamp: u64,
    }

    #[event]
    struct PairEnabledEvent has drop, store {
        pair_index: u32,
        timestamp: u64,
    }

    #[event]
    struct PairDisabledEvent has drop, store {
        pair_index: u32,
        timestamp: u64,
    }

    #[event]
    struct FeeUpdatedEvent has drop, store {
        old_fee: u64,
        new_fee: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization -- runs automatically on first publish
    // -------------------------------------------------------------------------

    fun init_module(admin: &signer) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);

        let authorized_pairs = smart_table::new<u32, bool>();

        // Enable the three core pairs at launch
        // Pair indices: verify at https://docs.supra.com/oracles/data-feeds/push-oracle
        smart_table::add(&mut authorized_pairs, 0u32, true); // SUPRA/USDT
        smart_table::add(&mut authorized_pairs, 1u32, true); // BTC/USDT
        smart_table::add(&mut authorized_pairs, 2u32, true); // ETH/USDT

        move_to(admin, OracleConfig {
            authorized_pairs,
            supra_usdt_pair: 0u32,
            btc_usdt_pair: 1u32,
            eth_usdt_pair: 2u32,
            holder_fee_supra: 100_000_000, // 1 SUPRA default fee per query
            treasury_addr: @eom,           // updated in deployment phase 4
            total_holder_queries: 0,
            total_agent_queries: 0,
            total_fees_collected: 0,
        });

        move_to(admin, CapRegistry {
            issued_count: 0,
            max_count: 2,  // oracle_node + arbiter
        });
    }

    // -------------------------------------------------------------------------
    // Admin configuration
    // -------------------------------------------------------------------------

    // Set treasury address (deployment phase 4)
    public entry fun set_treasury_addr(admin: &signer, treasury: address) acquires OracleConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<OracleConfig>(@eom).treasury_addr = treasury;
    }

    // Enable a new pair index for queries
    public entry fun enable_pair(admin: &signer, pair_index: u32) acquires OracleConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<OracleConfig>(@eom);
        if (!smart_table::contains(&config.authorized_pairs, pair_index)) {
            smart_table::add(&mut config.authorized_pairs, pair_index, true);
        } else {
            *smart_table::borrow_mut(&mut config.authorized_pairs, pair_index) = true;
        };
        event::emit(PairEnabledEvent { pair_index, timestamp: timestamp::now_seconds() });
    }

    // Disable a pair (e.g. deprecated feed)
    public entry fun disable_pair(admin: &signer, pair_index: u32) acquires OracleConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<OracleConfig>(@eom);
        if (smart_table::contains(&config.authorized_pairs, pair_index)) {
            *smart_table::borrow_mut(&mut config.authorized_pairs, pair_index) = false;
        };
        event::emit(PairDisabledEvent { pair_index, timestamp: timestamp::now_seconds() });
    }

    // Update the fee per holder query (governance applies via proposal)
    public entry fun set_holder_fee(admin: &signer, fee: u64) acquires OracleConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(fee > 0, E_ZERO_FEE);
        let config = borrow_global_mut<OracleConfig>(@eom);
        let old = config.holder_fee_supra;
        config.holder_fee_supra = fee;
        event::emit(FeeUpdatedEvent { old_fee: old, new_fee: fee, timestamp: timestamp::now_seconds() });
    }

    // Update well-known pair indices (if Supra re-indexes feeds)
    public entry fun set_known_pairs(
        admin: &signer,
        supra_usdt: u32,
        btc_usdt: u32,
        eth_usdt: u32,
    ) acquires OracleConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<OracleConfig>(@eom);
        config.supra_usdt_pair = supra_usdt;
        config.btc_usdt_pair   = btc_usdt;
        config.eth_usdt_pair   = eth_usdt;
    }

    // -------------------------------------------------------------------------
    // Capability issuance
    // -------------------------------------------------------------------------

    // Issued once to agent_oracle_node during its initialize() call
    public fun issue_agent_cap(admin: &signer): AgentOracleCap acquires CapRegistry {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let registry = borrow_global_mut<CapRegistry>(@eom);
        assert!(registry.issued_count < registry.max_count, E_CAP_ALREADY_ISSUED);
        registry.issued_count = registry.issued_count + 1;
        AgentOracleCap {}
    }

    // -------------------------------------------------------------------------
    // Tier 1 -- Empire Share holder queries (fee-based)
    // -------------------------------------------------------------------------

    // Query a single price feed. Caller proves ownership via share_obj_addr.
    // Fee collected in SUPRA, sent to treasury.
    public fun get_price_for_holder(
        caller: &signer,
        share_obj_addr: address,
        pair_index: u32,
    ): PriceFeed acquires OracleConfig {
        let caller_addr = signer::address_of(caller);

        assert!(
            eom_nft::is_empire_share_owner(caller_addr, share_obj_addr),
            E_NOT_EMPIRE_SHARE_HOLDER
        );

        let config = borrow_global_mut<OracleConfig>(@eom);
        assert!(is_pair_enabled_in(config, pair_index), E_PAIR_NOT_ENABLED);

        // Collect fee
        let fee_coins = coin::withdraw<SupraCoin>(caller, config.holder_fee_supra);
        coin::deposit<SupraCoin>(config.treasury_addr, fee_coins);

        config.total_holder_queries  = config.total_holder_queries + 1;
        config.total_fees_collected  = config.total_fees_collected + config.holder_fee_supra;

        let feed = fetch_price(pair_index);

        event::emit(HolderQueryEvent {
            caller: caller_addr,
            share_obj_addr,
            pair_index,
            price: feed.price,
            fee_paid: config.holder_fee_supra,
            timestamp: timestamp::now_seconds(),
        });

        feed
    }

    // Batch query -- up to MAX_BATCH_PAIRS in one call.
    // Single fee charged per query (fee * pair count).
    public fun get_prices_for_holder(
        caller: &signer,
        share_obj_addr: address,
        pair_indices: vector<u32>,
    ): vector<PriceFeed> acquires OracleConfig {
        let caller_addr = signer::address_of(caller);

        assert!(
            eom_nft::is_empire_share_owner(caller_addr, share_obj_addr),
            E_NOT_EMPIRE_SHARE_HOLDER
        );

        let count = (vector::length(&pair_indices) as u64);
        assert!(count <= MAX_BATCH_PAIRS, E_BATCH_TOO_LARGE);

        let config = borrow_global_mut<OracleConfig>(@eom);

        // Charge fee * number of pairs
        let total_fee = config.holder_fee_supra * count;
        let fee_coins = coin::withdraw<SupraCoin>(caller, total_fee);
        coin::deposit<SupraCoin>(config.treasury_addr, fee_coins);

        config.total_holder_queries = config.total_holder_queries + count;
        config.total_fees_collected = config.total_fees_collected + total_fee;

        let feeds: vector<PriceFeed> = vector::empty();
        let i = 0u64;
        while (i < count) {
            let pair_index = *vector::borrow(&pair_indices, i);
            assert!(is_pair_enabled_in(config, pair_index), E_PAIR_NOT_ENABLED);
            let feed = fetch_price(pair_index);
            vector::push_back(&mut feeds, feed);
            i = i + 1;
        };

        feeds
    }

    // -------------------------------------------------------------------------
    // Tier 2 -- Agent module queries (free, requires AgentOracleCap)
    // -------------------------------------------------------------------------

    // Single price query for agent modules. No fee, no events emitted for gas efficiency.
    // Used by agent_oracle_node and agent_arbiter (internal cross-agent calls).
    public fun get_price_for_agent(
        _cap: &AgentOracleCap,
        pair_index: u32,
    ): PriceFeed acquires OracleConfig {
        let config = borrow_global_mut<OracleConfig>(@eom);
        assert!(is_pair_enabled_in(config, pair_index), E_PAIR_NOT_ENABLED);
        config.total_agent_queries = config.total_agent_queries + 1;
        fetch_price(pair_index)
    }

    // Batch price query for agent modules. No fee.
    public fun get_prices_for_agent(
        _cap: &AgentOracleCap,
        pair_indices: vector<u32>,
    ): vector<PriceFeed> acquires OracleConfig {
        let count = (vector::length(&pair_indices) as u64);
        assert!(count <= MAX_BATCH_PAIRS, E_BATCH_TOO_LARGE);

        let config = borrow_global_mut<OracleConfig>(@eom);
        let feeds: vector<PriceFeed> = vector::empty();
        let i = 0u64;
        while (i < count) {
            let pair_index = *vector::borrow(&pair_indices, i);
            assert!(is_pair_enabled_in(config, pair_index), E_PAIR_NOT_ENABLED);
            vector::push_back(&mut feeds, fetch_price(pair_index));
            config.total_agent_queries = config.total_agent_queries + 1;
            i = i + 1;
        };
        feeds
    }

    // Validate signal price -- called by agent_strategist to cross-check
    // an ArbitrageSignal against the live oracle feed.
    // Returns true if the signal price is within tolerance_bps of the oracle price.
    public fun validate_signal_price(
        _cap: &AgentOracleCap,
        pair_index: u32,
        signal_price: u128,
        tolerance_bps: u64,
    ): bool acquires OracleConfig {
        let config = borrow_global_mut<OracleConfig>(@eom);
        assert!(is_pair_enabled_in(config, pair_index), E_PAIR_NOT_ENABLED);
        config.total_agent_queries = config.total_agent_queries + 1;

        let feed = fetch_price(pair_index);
        let oracle_price = feed.price;

        if (oracle_price == 0) {
            return false
        };

        // Compute absolute deviation in basis points
        let deviation_bps = if (signal_price > oracle_price) {
            ((signal_price - oracle_price) * 10000) / oracle_price
        } else {
            ((oracle_price - signal_price) * 10000) / oracle_price
        };

        (deviation_bps as u64) <= tolerance_bps
    }

    // -------------------------------------------------------------------------
    // Accessor helpers for PriceFeed fields
    // Agent modules use these instead of accessing struct fields directly.
    // -------------------------------------------------------------------------

    public fun price_of(feed: &PriceFeed): u128            { feed.price }
    public fun decimals_of(feed: &PriceFeed): u16          { feed.decimals }
    public fun round_of(feed: &PriceFeed): u64             { feed.round }
    public fun updated_at_of(feed: &PriceFeed): u64        { feed.updated_at }
    public fun pair_index_of(feed: &PriceFeed): u32        { feed.pair_index }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    // Fetch a single price from Supra oracle and pack into PriceFeed
    fun fetch_price(pair_index: u32): PriceFeed {
        let (price, decimals, updated_at, round) =
            supra_oracle_storage::get_price(pair_index);
        PriceFeed { pair_index, price, decimals, round, updated_at }
    }

    // Check if pair is enabled -- works on a reference to avoid re-borrow
    fun is_pair_enabled_in(config: &OracleConfig, pair_index: u32): bool {
        if (!smart_table::contains(&config.authorized_pairs, pair_index)) {
            return false
        };
        *smart_table::borrow(&config.authorized_pairs, pair_index)
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_pair_enabled(pair_index: u32): bool acquires OracleConfig {
        is_pair_enabled_in(borrow_global<OracleConfig>(@eom), pair_index)
    }

    #[view]
    public fun get_holder_fee(): u64 acquires OracleConfig {
        borrow_global<OracleConfig>(@eom).holder_fee_supra
    }

    #[view]
    public fun get_stats(): (u64, u64, u64) acquires OracleConfig {
        let c = borrow_global<OracleConfig>(@eom);
        (c.total_holder_queries, c.total_agent_queries, c.total_fees_collected)
    }

    #[view]
    public fun get_known_pairs(): (u32, u32, u32) acquires OracleConfig {
        let c = borrow_global<OracleConfig>(@eom);
        (c.supra_usdt_pair, c.btc_usdt_pair, c.eth_usdt_pair)
    }

    // Raw price view -- no access control, no fee. Use for dashboards / monitoring.
    #[view]
    public fun get_raw_price(pair_index: u32): (u128, u16, u64, u64) acquires OracleConfig {
        assert!(
            is_pair_enabled_in(borrow_global<OracleConfig>(@eom), pair_index),
            E_PAIR_NOT_ENABLED
        );
        let feed = fetch_price(pair_index);
        (feed.price, feed.decimals, feed.updated_at, feed.round)
    }
}
