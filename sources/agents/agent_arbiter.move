// Agent Arbiter -- House of Opportunity (Agent ID: 8)
// Scans Atmos pools for arbitrage spreads.
// Primary entry point of the EOM economic flow.
// Defines AgentQuorumProof and ArbitrageSignal -- shared by all agents.
module eom::agent_arbiter {

    use std::signer;
    use std::vector;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::timestamp;
    use aptos_std::table::{Self, Table};
    use eom::eom_nft;
    use eom::eom_oracle::{Self, AgentOracleCap};

    // -------------------------------------------------------------------------
    // Error codes (range 1400-1499, shared across agents)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1400;            // caller is not @eom
    const E_ALREADY_INITIALIZED: u64 = 1401;  // initialize already called
    const E_NOT_INITIALIZED: u64 = 1402;      // initialize not yet called
    const E_AGENT_NFT_NOT_FOUND: u64 = 1403;  // NFA NFT does not exist at stored address
    const E_AGENT_NOT_AUTHORIZED: u64 = 1404; // NFT owner is not @eom
    const E_PROOF_EXPIRED: u64 = 1405;        // quorum proof TTL exceeded
    const E_INSUFFICIENT_QUORUM: u64 = 1406;  // fewer than 2 agent IDs in proof
    const E_MISSING_REQUIRED_AGENT: u64 = 1407; // required agent not in proof

    // -------------------------------------------------------------------------
    // Agent constants
    // -------------------------------------------------------------------------

    const AGENT_ID: u8      = 8;
    const PROOF_TTL: u64    = 300;  // proof valid for 5 minutes
    const MIN_SPREAD_BPS: u64 = 30; // 0.30% minimum spread to signal

    // -------------------------------------------------------------------------
    // Shared types -- imported by agent_strategist and agent_liquidator
    // -------------------------------------------------------------------------

    // Quorum proof passed through cross-agent call chains.
    // Each agent adds its ID before forwarding to the next.
    // has drop: ephemeral, cannot be stored in global state.
    struct AgentQuorumProof has drop {
        approving_agents: vector<u8>,  // list of agent IDs that approved this action
        action_hash: vector<u8>,       // identifies the specific action being authorized
        expiry: u64,                   // unix timestamp after which proof is invalid
    }

    // TradeOrder -- built by Strategist, executed by Liquidator.
    // Defined here (Layer 3 base) to avoid circular import between the two.
    struct TradeOrder has store, copy, drop {
        order_id: u64,
        signal_id: u64,
        pair_index: u32,
        token_in: address,
        token_out: address,
        amount_in: u64,
        min_amount_out: u64,
        deadline: u64,
        created_by: u8,   // STRATEGIST_ID (2)
    }

    // Arbitrage opportunity identified by Arbiter
    struct ArbitrageSignal has store, copy, drop {
        signal_id: u64,
        pair_index: u32,       // Supra oracle pair index
        signal_price: u128,    // observed off-feed price (from pool)
        oracle_price: u128,    // Supra oracle reference price
        spread_bps: u64,       // (|signal - oracle| / oracle) * 10000
        recommended_size_supra: u64, // suggested trade size in SUPRA Quants
        confidence: u8,        // 0-100 confidence score
        created_at: u64,
        expires_at: u64,       // signal valid for 60s
    }

    // -------------------------------------------------------------------------
    // Agent capability (stored under @eom)
    // -------------------------------------------------------------------------

    struct ArbiterCapability has key {
        agent_nfa_object: address,  // object address of NFA #8
        oracle_cap: AgentOracleCap, // free oracle queries
        initialized: bool,
    }

    struct SignalQueue has key {
        signals: Table<u64, ArbitrageSignal>,
        next_id: u64,
        latest_signal_id: u64,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct ArbiterInitializedEvent has drop, store {
        nfa_object: address,
        timestamp: u64,
    }

    #[event]
    struct SignalCreatedEvent has drop, store {
        signal_id: u64,
        pair_index: u32,
        spread_bps: u64,
        confidence: u8,
        timestamp: u64,
    }

    #[event]
    struct ScanCompletedEvent has drop, store {
        pairs_scanned: u64,
        signals_created: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization (deployment Phase 2)
    // -------------------------------------------------------------------------

    public entry fun initialize(
        admin: &signer,
        nfa_obj_addr: address,
    ) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<ArbiterCapability>(@eom), E_ALREADY_INITIALIZED);

        let oracle_cap = eom_oracle::issue_agent_cap(admin);

        move_to(admin, ArbiterCapability {
            agent_nfa_object: nfa_obj_addr,
            oracle_cap,
            initialized: true,
        });

        move_to(admin, SignalQueue {
            signals: table::new<u64, ArbitrageSignal>(),
            next_id: 1,
            latest_signal_id: 0,
        });

        event::emit(ArbiterInitializedEvent {
            nfa_object: nfa_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Supra Automation entry -- scans configured pairs for spreads
    // -------------------------------------------------------------------------

    // Registered with Supra Automation, fires every 300s.
    // pair_indices: the oracle pairs to scan (passed as automation args).
    public entry fun scan_pools_automated(
        automation_signer: &signer,
        pair_indices: vector<u32>,
        spread_threshold_bps: u64,
    ) acquires ArbiterCapability, SignalQueue {
        assert!(signer::address_of(automation_signer) == @eom, E_NOT_ADMIN);
        assert!(exists<ArbiterCapability>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        let cap   = borrow_global<ArbiterCapability>(@eom);
        let count = vector::length(&pair_indices);
        let signals_created = 0u64;
        let i = 0u64;

        while (i < (count as u64)) {
            let pair_index = *vector::borrow(&pair_indices, i);

            // Fetch oracle reference price
            let feed = eom_oracle::get_price_for_agent(&cap.oracle_cap, pair_index);
            let oracle_price = eom_oracle::price_of(&feed);

            // Compute simulated spread (placeholder: real pool price via Atmos SDK)
            // TODO: replace pool_price with actual Atmos pool query when SDK ships
            let pool_price = oracle_price; // stub: equal prices = no spread
            let effective_threshold = if (spread_threshold_bps > 0) {
                spread_threshold_bps
            } else {
                MIN_SPREAD_BPS
            };

            let spread_bps = compute_spread_bps(oracle_price, pool_price);

            if (spread_bps >= effective_threshold && oracle_price > 0) {
                let signal = create_signal(pair_index, pool_price, oracle_price, spread_bps);
                store_signal(signal);
                signals_created = signals_created + 1;

                event::emit(SignalCreatedEvent {
                    signal_id: signal.signal_id,
                    pair_index,
                    spread_bps,
                    confidence: signal.confidence,
                    timestamp: timestamp::now_seconds(),
                });
            };

            i = i + 1;
        };

        event::emit(ScanCompletedEvent {
            pairs_scanned: (count as u64),
            signals_created,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Quorum proof construction -- called before forwarding to Strategist
    // -------------------------------------------------------------------------

    // Build a proof signed by Arbiter.
    // co_signer_id: a second agent that has already confirmed this action.
    public fun build_proof(
        action_hash: vector<u8>,
        co_signer_id: u8,
    ): AgentQuorumProof {
        assert!(exists<ArbiterCapability>(@eom), E_NOT_INITIALIZED);
        let agents = vector::empty<u8>();
        vector::push_back(&mut agents, AGENT_ID);
        vector::push_back(&mut agents, co_signer_id);
        AgentQuorumProof {
            approving_agents: agents,
            action_hash,
            expiry: timestamp::now_seconds() + PROOF_TTL,
        }
    }

    // Append Arbiter's ID to an existing proof (used when Arbiter counter-signs)
    public fun append_to_proof(proof: AgentQuorumProof): AgentQuorumProof {
        assert!(!vector::contains(&proof.approving_agents, &AGENT_ID), E_ALREADY_INITIALIZED);
        let AgentQuorumProof { approving_agents, action_hash, expiry } = proof;
        vector::push_back(&mut approving_agents, AGENT_ID);
        AgentQuorumProof { approving_agents, action_hash, expiry }
    }

    // -------------------------------------------------------------------------
    // Proof validation helpers (public -- used by all agents)
    // -------------------------------------------------------------------------

    public fun assert_valid_proof(proof: &AgentQuorumProof, required_ids: vector<u8>) {
        assert!(
            timestamp::now_seconds() < proof.expiry,
            E_PROOF_EXPIRED
        );
        assert!(
            vector::length(&proof.approving_agents) >= 2,
            E_INSUFFICIENT_QUORUM
        );
        let i = 0u64;
        let len = vector::length(&required_ids);
        while (i < len) {
            let required = *vector::borrow(&required_ids, i);
            assert!(
                vector::contains(&proof.approving_agents, &required),
                E_MISSING_REQUIRED_AGENT
            );
            i = i + 1;
        };
    }

    // -------------------------------------------------------------------------
    // Signal accessors (used by Strategist to read signal data)
    // -------------------------------------------------------------------------

    public fun get_latest_signal(): ArbitrageSignal acquires ArbiterCapability, SignalQueue {
        assert_agent_identity();
        let queue = borrow_global<SignalQueue>(@eom);
        *table::borrow(&queue.signals, queue.latest_signal_id)
    }

    // TradeOrder constructors and accessors
    public fun new_trade_order(
        order_id: u64, signal_id: u64, pair_index: u32,
        token_in: address, token_out: address,
        amount_in: u64, min_amount_out: u64, deadline: u64, created_by: u8,
    ): TradeOrder {
        TradeOrder { order_id, signal_id, pair_index, token_in, token_out,
                     amount_in, min_amount_out, deadline, created_by }
    }
    public fun order_id(o: &TradeOrder): u64           { o.order_id }
    public fun order_amount_in(o: &TradeOrder): u64    { o.amount_in }
    public fun order_min_out(o: &TradeOrder): u64      { o.min_amount_out }
    public fun order_token_in(o: &TradeOrder): address { o.token_in }
    public fun order_token_out(o: &TradeOrder): address { o.token_out }
    public fun order_deadline(o: &TradeOrder): u64     { o.deadline }

    public fun signal_id(s: &ArbitrageSignal): u64               { s.signal_id }
    public fun signal_pair_index(s: &ArbitrageSignal): u32      { s.pair_index }
    public fun signal_oracle_price(s: &ArbitrageSignal): u128   { s.oracle_price }
    public fun signal_spread_bps(s: &ArbitrageSignal): u64      { s.spread_bps }
    public fun signal_size(s: &ArbitrageSignal): u64            { s.recommended_size_supra }
    public fun signal_confidence(s: &ArbitrageSignal): u8       { s.confidence }
    public fun signal_expires_at(s: &ArbitrageSignal): u64      { s.expires_at }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    fun assert_agent_identity() acquires ArbiterCapability {
        let cap = borrow_global<ArbiterCapability>(@eom);
        assert!(eom_nft::nfa_agent_exists(cap.agent_nfa_object), E_AGENT_NFT_NOT_FOUND);
        let nfa_obj = object::address_to_object<eom_nft::NFAAgent>(cap.agent_nfa_object);
        assert!(object::owner(nfa_obj) == @eom, E_AGENT_NOT_AUTHORIZED);
    }

    fun create_signal(
        pair_index: u32,
        pool_price: u128,
        oracle_price: u128,
        spread_bps: u64,
    ): ArbitrageSignal acquires SignalQueue {
        let queue  = borrow_global_mut<SignalQueue>(@eom);
        let id     = queue.next_id;
        queue.next_id = queue.next_id + 1;
        queue.latest_signal_id = id;
        let now = timestamp::now_seconds();
        ArbitrageSignal {
            signal_id: id,
            pair_index,
            signal_price: pool_price,
            oracle_price,
            spread_bps,
            recommended_size_supra: compute_trade_size(spread_bps),
            confidence: compute_confidence(spread_bps),
            created_at: now,
            expires_at: now + 60,
        }
    }

    fun store_signal(signal: ArbitrageSignal) acquires SignalQueue {
        let queue = borrow_global_mut<SignalQueue>(@eom);
        let id    = signal.signal_id;
        if (table::contains(&queue.signals, id)) {
            table::remove(&mut queue.signals, id);
        };
        table::add(&mut queue.signals, id, signal);
    }

    fun compute_spread_bps(oracle_price: u128, pool_price: u128): u64 {
        if (oracle_price == 0) { return 0 };
        let diff = if (pool_price > oracle_price) {
            pool_price - oracle_price
        } else {
            oracle_price - pool_price
        };
        (((diff * 10000) / oracle_price) as u64)
    }

    fun compute_trade_size(spread_bps: u64): u64 {
        // Base: 10 SUPRA per basis point of spread, capped at 10000 SUPRA
        let base = spread_bps * 1_000_000_000; // 10 SUPRA per bps
        if (base > 1_000_000_000_000) { 1_000_000_000_000 } else { base }
    }

    fun compute_confidence(spread_bps: u64): u8 {
        // Higher spread = higher confidence, capped at 95
        let c = spread_bps / 2;
        if (c > 95) { 95u8 } else { (c as u8) }
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_initialized(): bool { exists<ArbiterCapability>(@eom) }

    #[view]
    public fun get_signal_count(): u64 acquires SignalQueue {
        borrow_global<SignalQueue>(@eom).next_id - 1
    }

    #[view]
    public fun get_latest_signal_id(): u64 acquires SignalQueue {
        borrow_global<SignalQueue>(@eom).latest_signal_id
    }
}
