// Agent Liquidator -- House of Action (Agent ID: 4)
// Consumes validated TradeOrders from agent_strategist's queue and
// executes swaps via eom_trading (stub until Atmos SDK ships).
// Runs as a Supra Automation task, processes up to MAX_ORDERS_PER_CYCLE per tick.
module eom::agent_liquidator {

    use std::signer;
    use std::vector;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::timestamp;
    use eom::eom_nft;
    use eom::eom_trading::{Self, LiquidatorCapability};
    use eom::agent_arbiter::{Self, TradeOrder};
    use eom::agent_strategist;

    // -------------------------------------------------------------------------
    // Error codes (range 1400-1499, shared across agents)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1400;              // caller is not @eom
    const E_ALREADY_INITIALIZED: u64 = 1401;   // initialize already called
    const E_NOT_INITIALIZED: u64 = 1402;       // initialize not yet called
    const E_AGENT_NFT_NOT_FOUND: u64 = 1403;   // NFA NFT does not exist at stored address
    const E_AGENT_NOT_AUTHORIZED: u64 = 1404;  // NFT owner is not @eom
    const E_INSUFFICIENT_QUORUM: u64 = 1406;   // fewer than 2 agent IDs in validated_by
    const E_MISSING_REQUIRED_AGENT: u64 = 1407; // required agent ID not in validated_by

    // -------------------------------------------------------------------------
    // Agent constants
    // -------------------------------------------------------------------------

    const AGENT_ID: u8      = 4;
    const STRATEGIST_ID: u8 = 2;
    const ORACLE_ID: u8     = 3;

    const MIN_QUORUM: u64          = 2;
    const MAX_ORDERS_PER_CYCLE: u64 = 5; // gas bound per automation tick

    // -------------------------------------------------------------------------
    // Agent capability (stored under @eom)
    // -------------------------------------------------------------------------

    struct LiquidatorCap has key {
        agent_nfa_object: address,
        liquidator_cap: LiquidatorCapability, // gate for eom_trading::execute_swap
        initialized: bool,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct LiquidatorInitializedEvent has drop, store {
        nfa_object: address,
        timestamp: u64,
    }

    #[event]
    struct OrderExecutedEvent has drop, store {
        order_id: u64,
        amount_in: u64,
        amount_out: u64,  // 0 in stub mode
        is_stub: bool,
        timestamp: u64,
    }

    #[event]
    struct OrderExpiredEvent has drop, store {
        order_id: u64,
        deadline: u64,
        skipped_at: u64,
    }

    #[event]
    struct OrderSkippedEvent has drop, store {
        order_id: u64,
        reason: u64,    // error code that caused the skip
        timestamp: u64,
    }

    #[event]
    struct ExecutionCycleEvent has drop, store {
        orders_processed: u64,
        orders_skipped: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization (deployment Phase 2)
    // -------------------------------------------------------------------------

    public entry fun initialize(admin: &signer, nfa_obj_addr: address) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<LiquidatorCap>(@eom), E_ALREADY_INITIALIZED);

        // Obtain the one-time LiquidatorCapability from eom_trading
        let liquidator_cap = eom_trading::issue_liquidator_cap(admin);

        move_to(admin, LiquidatorCap {
            agent_nfa_object: nfa_obj_addr,
            liquidator_cap,
            initialized: true,
        });

        event::emit(LiquidatorInitializedEvent {
            nfa_object: nfa_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Supra Automation entry -- consumes pending orders and executes swaps
    // -------------------------------------------------------------------------

    // Registered with Supra Automation.
    // Drains up to MAX_ORDERS_PER_CYCLE orders from the Strategist queue per tick.
    public entry fun execute_pending_orders_automated(
        automation_signer: &signer,
    ) acquires LiquidatorCap {
        assert!(signer::address_of(automation_signer) == @eom, E_NOT_ADMIN);
        assert!(exists<LiquidatorCap>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        let processed = 0u64;
        let skipped   = 0u64;
        let i         = 0u64;

        while (i < MAX_ORDERS_PER_CYCLE && agent_strategist::has_pending_orders()) {
            let (order, validated_by) = agent_strategist::pop_pending_order();
            let executed = process_single_order(order, validated_by);
            if (executed) {
                processed = processed + 1;
            } else {
                skipped = skipped + 1;
            };
            i = i + 1;
        };

        event::emit(ExecutionCycleEvent {
            orders_processed: processed,
            orders_skipped:   skipped,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    // Validate, build params, and execute one order.
    // Returns true if the swap was attempted (including stub mode).
    // Returns false and emits a skip/expire event if the order is invalid.
    // Never aborts -- bad orders are skipped so the automation cycle continues.
    fun process_single_order(
        order: TradeOrder,
        validated_by: vector<u8>,
    ): bool acquires LiquidatorCap {
        let now      = timestamp::now_seconds();
        let order_id = agent_arbiter::order_id(&order);

        // Quorum check: STRATEGIST_ID and ORACLE_ID must both be in validated_by
        let quorum_ok =
            vector::length(&validated_by) >= MIN_QUORUM &&
            vector::contains(&validated_by, &STRATEGIST_ID) &&
            vector::contains(&validated_by, &ORACLE_ID);

        if (!quorum_ok) {
            event::emit(OrderSkippedEvent {
                order_id,
                reason: E_INSUFFICIENT_QUORUM,
                timestamp: now,
            });
            return false
        };

        // Deadline check
        let deadline = agent_arbiter::order_deadline(&order);
        if (deadline < now) {
            event::emit(OrderExpiredEvent {
                order_id,
                deadline,
                skipped_at: now,
            });
            return false
        };

        // Build swap params from the validated TradeOrder
        let params = eom_trading::new_swap_params(
            agent_arbiter::order_token_in(&order),
            agent_arbiter::order_token_out(&order),
            agent_arbiter::order_amount_in(&order),
            agent_arbiter::order_min_out(&order),
            deadline,
        );

        // Execute swap -- returns 0 and emits StubTradeEvent when is_live = false
        let cap        = borrow_global<LiquidatorCap>(@eom);
        let amount_in  = agent_arbiter::order_amount_in(&order);
        let amount_out = eom_trading::execute_swap(&cap.liquidator_cap, @eom, params);

        event::emit(OrderExecutedEvent {
            order_id,
            amount_in,
            amount_out,
            is_stub: amount_out == 0,
            timestamp: now,
        });

        // TODO: when Atmos SDK is live and amount_out > 0,
        //   record profit in eom_treasury via TreasuryWriteCap.
        //   Add treasury_cap: TreasuryWriteCap to LiquidatorCap and wire up here.

        true
    }

    fun assert_agent_identity() acquires LiquidatorCap {
        let cap = borrow_global<LiquidatorCap>(@eom);
        assert!(eom_nft::nfa_agent_exists(cap.agent_nfa_object), E_AGENT_NFT_NOT_FOUND);
        let nfa_obj = object::address_to_object<eom_nft::NFAAgent>(cap.agent_nfa_object);
        assert!(object::owner(nfa_obj) == @eom, E_AGENT_NOT_AUTHORIZED);
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_initialized(): bool { exists<LiquidatorCap>(@eom) }
}
