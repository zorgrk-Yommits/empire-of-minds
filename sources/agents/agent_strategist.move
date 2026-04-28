// Agent Strategist -- House of War (Agent ID: 2)
// Validates ArbitrageSignals from Arbiter via Oracle Node cross-check.
// Stores validated TradeOrders in a queue for agent_liquidator to consume.
// Does NOT call agent_liquidator directly -- avoids circular module dependency.
module eom::agent_strategist {

    use std::signer;
    use std::vector;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::timestamp;
    use aptos_std::table::{Self, Table};
    use eom::eom_nft;
    use eom::agent_arbiter::{Self, ArbitrageSignal, TradeOrder};
    use eom::agent_oracle_node;

    // -------------------------------------------------------------------------
    // Error codes (range 1400-1499, shared across agents)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1400;             // caller is not @eom
    const E_ALREADY_INITIALIZED: u64 = 1401;  // initialize already called
    const E_NOT_INITIALIZED: u64 = 1402;      // initialize not yet called
    const E_AGENT_NFT_NOT_FOUND: u64 = 1403;  // NFA NFT does not exist at stored address
    const E_AGENT_NOT_AUTHORIZED: u64 = 1404; // NFT owner is not @eom
    const E_NO_PENDING_ORDERS: u64 = 1412;    // queue is empty when pop was called

    // -------------------------------------------------------------------------
    // Agent constants
    // -------------------------------------------------------------------------

    const AGENT_ID: u8   = 2;
    const ARBITER_ID: u8 = 8;
    const ORACLE_ID: u8  = 3;

    // Signal tolerance: accept signals within 200 bps of oracle price
    const SIGNAL_TOLERANCE_BPS: u64 = 200;

    // -------------------------------------------------------------------------
    // State
    // -------------------------------------------------------------------------

    struct StrategistCapability has key {
        agent_nfa_object: address,
        initialized: bool,
    }

    // A validated TradeOrder stored until Liquidator consumes it.
    // validated_by: agent IDs that confirmed this order
    //   [ARBITER_ID(8), STRATEGIST_ID(2), ORACLE_ID(3)]
    struct PendingEntry has store, drop {
        order: TradeOrder,
        validated_by: vector<u8>,
        queued_at: u64,
    }

    struct OrderQueue has key {
        pending: Table<u64, PendingEntry>,
        next_order_id: u64,         // TradeOrder.order_id counter (always increments)
        next_pending_id: u64,       // pending table key counter (only for accepted orders)
        next_consume_id: u64,       // Liquidator's sequential read pointer
        last_processed_signal_id: u64, // prevents re-processing the same signal
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct StrategistInitializedEvent has drop, store {
        nfa_object: address,
        timestamp: u64,
    }

    #[event]
    struct SignalProcessedEvent has drop, store {
        signal_id: u64,
        pair_index: u32,
        spread_bps: u64,
        oracle_validated: bool,
        order_queued: bool,
        timestamp: u64,
    }

    #[event]
    struct OrderQueuedEvent has drop, store {
        order_id: u64,
        signal_id: u64,
        amount_in: u64,
        pending_id: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization
    // -------------------------------------------------------------------------

    public entry fun initialize(admin: &signer, nfa_obj_addr: address) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<StrategistCapability>(@eom), E_ALREADY_INITIALIZED);

        move_to(admin, StrategistCapability {
            agent_nfa_object: nfa_obj_addr,
            initialized: true,
        });

        move_to(admin, OrderQueue {
            pending: table::new(),
            next_order_id: 1,
            next_pending_id: 1,
            next_consume_id: 1,
            last_processed_signal_id: 0,
        });

        event::emit(StrategistInitializedEvent {
            nfa_object: nfa_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Supra Automation entry -- validates latest arbiter signal, queues order
    // -------------------------------------------------------------------------

    // Registered with Supra Automation, fires after each Arbiter scan cycle.
    // Reads the latest ArbitrageSignal, cross-checks via Oracle Node,
    // and pushes a TradeOrder into the pending queue for Liquidator.
    public entry fun process_latest_signal_automated(
        automation_signer: &signer,
    ) acquires StrategistCapability, OrderQueue {
        assert!(signer::address_of(automation_signer) == @eom, E_NOT_ADMIN);
        assert!(exists<StrategistCapability>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        // Bail out early if Arbiter has no new signal since last cycle
        let latest_signal_id = agent_arbiter::get_latest_signal_id();
        let already_processed = {
            let q = borrow_global<OrderQueue>(@eom);
            q.last_processed_signal_id >= latest_signal_id
        };
        if (already_processed || latest_signal_id == 0) { return };

        let signal = agent_arbiter::get_latest_signal();
        let now    = timestamp::now_seconds();

        // Discard stale signals
        if (agent_arbiter::signal_expires_at(&signal) < now) {
            mark_signal_processed(latest_signal_id);
            return
        };

        let pair_index   = agent_arbiter::signal_pair_index(&signal);
        let signal_price = agent_arbiter::signal_oracle_price(&signal);
        let spread_bps   = agent_arbiter::signal_spread_bps(&signal);

        // Cross-check with Oracle Node (satisfies 2-agent quorum requirement)
        let oracle_valid = agent_oracle_node::validate_signal_price(
            pair_index,
            signal_price,
            SIGNAL_TOLERANCE_BPS,
        );

        if (oracle_valid) {
            // Build order first (separate mutable borrow of OrderQueue for next_order_id)
            let order    = build_trade_order(&signal);
            let order_id = agent_arbiter::order_id(&order);
            let amount_in = agent_arbiter::order_amount_in(&order);

            let validated_by = vector::empty<u8>();
            vector::push_back(&mut validated_by, ARBITER_ID);
            vector::push_back(&mut validated_by, AGENT_ID);
            vector::push_back(&mut validated_by, ORACLE_ID);

            let pending_id = add_to_queue(order, validated_by, latest_signal_id, now);

            event::emit(OrderQueuedEvent {
                order_id,
                signal_id: latest_signal_id,
                amount_in,
                pending_id,
                timestamp: now,
            });
        } else {
            mark_signal_processed(latest_signal_id);
        };

        event::emit(SignalProcessedEvent {
            signal_id: latest_signal_id,
            pair_index,
            spread_bps,
            oracle_validated: oracle_valid,
            order_queued: oracle_valid,
            timestamp: now,
        });
    }

    // -------------------------------------------------------------------------
    // Public API for agent_liquidator
    // -------------------------------------------------------------------------

    // Returns true if there is at least one pending order to consume.
    public fun has_pending_orders(): bool acquires OrderQueue {
        let queue = borrow_global<OrderQueue>(@eom);
        table::contains(&queue.pending, queue.next_consume_id)
    }

    // Removes and returns the next pending order from the queue.
    // Returns (order, validated_by_agent_ids).
    // Aborts with E_NO_PENDING_ORDERS if the queue is empty.
    public fun pop_pending_order(): (TradeOrder, vector<u8>) acquires OrderQueue {
        let queue      = borrow_global_mut<OrderQueue>(@eom);
        let consume_id = queue.next_consume_id;
        assert!(table::contains(&queue.pending, consume_id), E_NO_PENDING_ORDERS);
        queue.next_consume_id = consume_id + 1;
        let PendingEntry { order, validated_by, queued_at: _ } =
            table::remove(&mut queue.pending, consume_id);
        (order, validated_by)
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    // Queue a validated order and mark the signal as processed in one borrow.
    fun add_to_queue(
        order: TradeOrder,
        validated_by: vector<u8>,
        signal_id: u64,
        queued_at: u64,
    ): u64 acquires OrderQueue {
        let queue      = borrow_global_mut<OrderQueue>(@eom);
        let pending_id = queue.next_pending_id;
        queue.next_pending_id = pending_id + 1;
        queue.last_processed_signal_id = signal_id;
        table::add(&mut queue.pending, pending_id, PendingEntry {
            order,
            validated_by,
            queued_at,
        });
        pending_id
    }

    // Mark a signal as processed without queuing an order (oracle rejected).
    fun mark_signal_processed(signal_id: u64) acquires OrderQueue {
        borrow_global_mut<OrderQueue>(@eom).last_processed_signal_id = signal_id;
    }

    fun assert_agent_identity() acquires StrategistCapability {
        let cap = borrow_global<StrategistCapability>(@eom);
        assert!(eom_nft::nfa_agent_exists(cap.agent_nfa_object), E_AGENT_NFT_NOT_FOUND);
        let nfa_obj = object::address_to_object<eom_nft::NFAAgent>(cap.agent_nfa_object);
        assert!(object::owner(nfa_obj) == @eom, E_AGENT_NOT_AUTHORIZED);
    }

    fun build_trade_order(signal: &ArbitrageSignal): TradeOrder acquires OrderQueue {
        let queue    = borrow_global_mut<OrderQueue>(@eom);
        let order_id = queue.next_order_id;
        queue.next_order_id = order_id + 1;

        let amount_in = agent_arbiter::signal_size(signal);
        // 2% slippage floor: min_out = amount_in * 9800 / 10000
        let min_out   = ((((amount_in as u128) * 9800) / 10000) as u64);
        let now       = timestamp::now_seconds();

        agent_arbiter::new_trade_order(
            order_id,
            agent_arbiter::signal_id(signal),
            agent_arbiter::signal_pair_index(signal),
            @eom, // token_in stub: real addresses wired when Atmos SDK ships
            @eom, // token_out stub
            amount_in,
            min_out,
            now + 120,
            AGENT_ID,
        )
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_initialized(): bool { exists<StrategistCapability>(@eom) }

    #[view]
    public fun get_pending_count(): u64 acquires OrderQueue {
        let queue = borrow_global<OrderQueue>(@eom);
        queue.next_pending_id - queue.next_consume_id
    }

    #[view]
    public fun get_total_orders_queued(): u64 acquires OrderQueue {
        borrow_global<OrderQueue>(@eom).next_pending_id - 1
    }
}
