// Agent Keeper -- House of Memory (Agent ID: 6)
// Archives system state snapshots and logs cross-agent events.
// Runs a periodic heartbeat automation to verify system health.
// Acts as the on-chain audit trail for the EOM economic flow.
module eom::agent_keeper {

    use std::signer;
    use std::vector;
    use supra_framework::event;
    use supra_framework::object;
    use supra_framework::timestamp;
    use aptos_std::table::{Self, Table};
    use eom::eom_nft;
    use eom::eom_treasury;
    use eom::agent_arbiter;
    use eom::agent_strategist;

    // -------------------------------------------------------------------------
    // Error codes (range 1400-1499, shared across agents)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1400;             // caller is not @eom
    const E_ALREADY_INITIALIZED: u64 = 1401;  // initialize already called
    const E_NOT_INITIALIZED: u64 = 1402;      // initialize not yet called
    const E_AGENT_NFT_NOT_FOUND: u64 = 1403;  // NFA NFT does not exist at stored address
    const E_AGENT_NOT_AUTHORIZED: u64 = 1404; // NFT owner is not @eom

    const AGENT_ID: u8 = 6;

    // Ring buffer size for log entries (gas safety)
    const MAX_LOG_ENTRIES: u64 = 5000;

    // -------------------------------------------------------------------------
    // Agent capability and state
    // -------------------------------------------------------------------------

    struct KeeperCapability has key {
        agent_nfa_object: address,
        initialized: bool,
    }

    struct LogEntry has store, drop {
        seq: u64,
        source: vector<u8>,   // e.g. b"agent_arbiter", b"agent_liquidator"
        payload: vector<u8>,  // BCS-encoded or summary bytes
        logged_at: u64,
    }

    struct KeeperLog has key {
        entries: Table<u64, LogEntry>,
        next_seq: u64,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct KeeperInitializedEvent has drop, store {
        nfa_object: address,
        timestamp: u64,
    }

    #[event]
    struct LogEntryRecordedEvent has drop, store {
        seq: u64,
        logged_at: u64,
    }

    #[event]
    struct SystemHeartbeatEvent has drop, store {
        signal_count: u64,
        pending_orders: u64,
        treasury_balance: u64,
        log_seq: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization (deployment Phase 2)
    // -------------------------------------------------------------------------

    public entry fun initialize(admin: &signer, nfa_obj_addr: address) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<KeeperCapability>(@eom), E_ALREADY_INITIALIZED);

        move_to(admin, KeeperCapability {
            agent_nfa_object: nfa_obj_addr,
            initialized: true,
        });

        move_to(admin, KeeperLog {
            entries: table::new(),
            next_seq: 0,
        });

        event::emit(KeeperInitializedEvent {
            nfa_object: nfa_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Public log entry point -- callable by @eom admin
    // -------------------------------------------------------------------------

    // Record an event from any @eom-authorized context.
    // source: human-readable module name (e.g. b"agent_arbiter")
    // payload: summary bytes representing the event
    public entry fun log_event(
        admin: &signer,
        source: vector<u8>,
        payload: vector<u8>,
    ) acquires KeeperCapability, KeeperLog {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(exists<KeeperCapability>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();
        append_log_entry(source, payload);
    }

    // -------------------------------------------------------------------------
    // Supra Automation entry -- hourly system heartbeat
    // -------------------------------------------------------------------------

    // Registered with Supra Automation (recommended interval: 3600s).
    // Reads live system metrics and emits SystemHeartbeatEvent.
    public entry fun heartbeat_automated(
        automation_signer: &signer,
    ) acquires KeeperCapability, KeeperLog {
        assert!(signer::address_of(automation_signer) == @eom, E_NOT_ADMIN);
        assert!(exists<KeeperCapability>(@eom), E_NOT_INITIALIZED);
        assert_agent_identity();

        let now              = timestamp::now_seconds();
        let signal_count     = agent_arbiter::get_signal_count();
        let pending_orders   = agent_strategist::get_pending_count();
        let treasury_balance = eom_treasury::get_vault_balance();

        // Read log_seq in a scoped borrow so append_log_entry can borrow mutably after
        let log_seq = {
            let log = borrow_global<KeeperLog>(@eom);
            log.next_seq
        };

        event::emit(SystemHeartbeatEvent {
            signal_count,
            pending_orders,
            treasury_balance,
            log_seq,
            timestamp: now,
        });

        append_log_entry(b"heartbeat_automated", b"system_health_snapshot");
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    // Appends a log entry with ring-wrap at MAX_LOG_ENTRIES.
    fun append_log_entry(source: vector<u8>, payload: vector<u8>) acquires KeeperLog {
        let log  = borrow_global_mut<KeeperLog>(@eom);
        let seq  = log.next_seq;
        let slot = seq % MAX_LOG_ENTRIES;

        if (table::contains(&log.entries, slot)) {
            table::remove(&mut log.entries, slot);
        };
        table::add(&mut log.entries, slot, LogEntry {
            seq,
            source,
            payload,
            logged_at: timestamp::now_seconds(),
        });

        log.next_seq = seq + 1;

        event::emit(LogEntryRecordedEvent {
            seq,
            logged_at: timestamp::now_seconds(),
        });
    }

    fun assert_agent_identity() acquires KeeperCapability {
        let cap = borrow_global<KeeperCapability>(@eom);
        assert!(eom_nft::nfa_agent_exists(cap.agent_nfa_object), E_AGENT_NFT_NOT_FOUND);
        let nfa_obj = object::address_to_object<eom_nft::NFAAgent>(cap.agent_nfa_object);
        assert!(object::owner(nfa_obj) == @eom, E_AGENT_NOT_AUTHORIZED);
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun is_initialized(): bool { exists<KeeperCapability>(@eom) }

    #[view]
    public fun get_log_count(): u64 acquires KeeperLog {
        borrow_global<KeeperLog>(@eom).next_seq
    }
}
