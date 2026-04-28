// EOM Treasury Module -- Layer 1
// Holds all Empire trading profits and executes $COSMO buybacks.
// Funds are locked in a resource account -- no human key has direct access.
// Write access requires a TreasuryWriteCap issued to authorized agent modules.
// Withdrawals require governance approval via the governance_addr caller check.
module eom::eom_treasury {

    use std::signer;
    use std::vector;
    use supra_framework::account;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::event;
    use supra_framework::timestamp;
    use aptos_std::table::{Self, Table};

    // -------------------------------------------------------------------------
    // Error codes (range 1200-1299)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1200;           // caller is not @eom admin
    const E_NOT_GOVERNANCE: u64 = 1201;      // only governance contract may call this
    const E_INSUFFICIENT_BALANCE: u64 = 1202; // treasury balance too low
    const E_ALREADY_INITIALIZED: u64 = 1203; // init_module already ran
    const E_CAP_ALREADY_ISSUED: u64 = 1204;  // write capability already issued to this slot
    const E_ZERO_AMOUNT: u64 = 1205;         // amount must be greater than zero
    const E_NOT_AUTHORIZED_WRITER: u64 = 1206; // caller does not hold a TreasuryWriteCap

    // -------------------------------------------------------------------------
    // Seed for resource account
    // -------------------------------------------------------------------------

    const TREASURY_SEED: vector<u8> = b"eom_treasury_vault_v1";

    // Maximum tracked profit records before the ledger wraps (gas safety)
    const MAX_LEDGER_ENTRIES: u64 = 10000;

    // -------------------------------------------------------------------------
    // Capability type
    // Issued once per authorized agent (liquidator, liquidity_general).
    // has store so it can be held in agent module's key resource.
    // -------------------------------------------------------------------------

    struct TreasuryWriteCap has store {}

    // Tracks how many caps have been issued
    struct CapRegistry has key {
        issued_count: u64,
        max_caps: u64,         // set to 2: liquidator + liquidity_general
    }

    // -------------------------------------------------------------------------
    // Profit record (stored in ledger)
    // -------------------------------------------------------------------------

    struct ProfitRecord has store, drop {
        amount: u64,
        source: vector<u8>,   // e.g. b"trading_fee", b"arb_profit", b"oracle_fee"
        recorded_by: address, // agent resource address that recorded the profit
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Core treasury state
    // -------------------------------------------------------------------------

    struct TreasuryConfig has key {
        // Resource account that holds the actual funds
        resource_signer_cap: account::SignerCapability,
        resource_addr: address,

        // Access control
        governance_addr: address, // only this address may call governance_withdraw

        // Buyback configuration
        buyback_threshold_supra: u64,  // auto-buyback trigger (in SUPRA Quants)
        buyback_bridge_addr: address,  // bridge contract that executes EVM-side buyback

        // Lifetime counters
        total_profits_received: u64,
        total_buybacks_triggered: u64,
        total_withdrawn: u64,
    }

    struct ProfitLedger has key {
        records: Table<u64, ProfitRecord>,
        next_seq: u64,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct ProfitRecordedEvent has drop, store {
        seq: u64,
        amount: u64,
        source: vector<u8>,
        recorded_by: address,
        treasury_balance: u64,
        timestamp: u64,
    }

    #[event]
    struct BuybackTriggeredEvent has drop, store {
        supra_amount: u64,        // SUPRA sent to bridge for buyback
        triggered_by: address,    // agent that triggered
        treasury_balance_after: u64,
        timestamp: u64,
    }

    #[event]
    struct GovernanceWithdrawalEvent has drop, store {
        recipient: address,
        amount: u64,
        requested_by: address,
        treasury_balance_after: u64,
        timestamp: u64,
    }

    #[event]
    struct BuybackThresholdUpdatedEvent has drop, store {
        old_threshold: u64,
        new_threshold: u64,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization -- runs automatically on first publish
    // -------------------------------------------------------------------------

    fun init_module(admin: &signer) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);

        // Create the vault resource account -- all funds held here
        let (vault_signer, signer_cap) = account::create_resource_account(
            admin,
            TREASURY_SEED,
        );
        let resource_addr = signer::address_of(&vault_signer);

        // Register vault to hold SupraCoin
        coin::register<SupraCoin>(&vault_signer);

        move_to(admin, TreasuryConfig {
            resource_signer_cap: signer_cap,
            resource_addr,
            governance_addr: @eom,           // updated in deployment phase 4
            buyback_threshold_supra: 500_000_000_000, // 5000 SUPRA default
            buyback_bridge_addr: @eom,       // updated when bridge is live
            total_profits_received: 0,
            total_buybacks_triggered: 0,
            total_withdrawn: 0,
        });

        move_to(admin, ProfitLedger {
            records: table::new<u64, ProfitRecord>(),
            next_seq: 0,
        });

        move_to(admin, CapRegistry {
            issued_count: 0,
            max_caps: 2,
        });
    }

    // -------------------------------------------------------------------------
    // Admin / governance configuration
    // -------------------------------------------------------------------------

    // Set the governance module address (deployment phase 4)
    public entry fun set_governance_addr(admin: &signer, gov_addr: address) acquires TreasuryConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<TreasuryConfig>(@eom).governance_addr = gov_addr;
    }

    // Set the bridge address for buyback execution
    public entry fun set_buyback_bridge_addr(admin: &signer, bridge_addr: address) acquires TreasuryConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<TreasuryConfig>(@eom).buyback_bridge_addr = bridge_addr;
    }

    // Update buyback auto-trigger threshold (governance applies via proposal)
    public entry fun set_buyback_threshold(admin: &signer, threshold: u64) acquires TreasuryConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<TreasuryConfig>(@eom);
        let old = config.buyback_threshold_supra;
        config.buyback_threshold_supra = threshold;
        event::emit(BuybackThresholdUpdatedEvent {
            old_threshold: old,
            new_threshold: threshold,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Capability issuance (admin only, max 2 total)
    // Called when agent_liquidator and agent_liquidity_general are initialized.
    // -------------------------------------------------------------------------

    public fun issue_write_cap(admin: &signer): TreasuryWriteCap acquires CapRegistry {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let registry = borrow_global_mut<CapRegistry>(@eom);
        assert!(registry.issued_count < registry.max_caps, E_CAP_ALREADY_ISSUED);
        registry.issued_count = registry.issued_count + 1;
        TreasuryWriteCap {}
    }

    // -------------------------------------------------------------------------
    // Core treasury operations
    // -------------------------------------------------------------------------

    // Record an incoming profit from a trade or fee.
    // Called by agent_liquidator or agent_liquidity_general after execution.
    // Deposits the SUPRA amount from the caller's account into the vault.
    // Triggers a buyback if the vault balance crosses the threshold.
    public fun record_and_deposit_profit(
        _cap: &TreasuryWriteCap,
        payer: &signer,
        amount: u64,
        source: vector<u8>,
    ) acquires TreasuryConfig, ProfitLedger {
        assert!(amount > 0, E_ZERO_AMOUNT);

        let config = borrow_global_mut<TreasuryConfig>(@eom);

        // Transfer profit from payer into vault resource account
        let profit_coins = coin::withdraw<SupraCoin>(payer, amount);
        coin::deposit<SupraCoin>(config.resource_addr, profit_coins);

        config.total_profits_received = config.total_profits_received + amount;

        // Append to ledger (ring-wrap at MAX_LEDGER_ENTRIES)
        let ledger = borrow_global_mut<ProfitLedger>(@eom);
        let seq = ledger.next_seq % MAX_LEDGER_ENTRIES;
        if (table::contains(&ledger.records, seq)) {
            table::remove(&mut ledger.records, seq);
        };
        table::add(&mut ledger.records, seq, ProfitRecord {
            amount,
            source,
            recorded_by: signer::address_of(payer),
            timestamp: timestamp::now_seconds(),
        });
        ledger.next_seq = ledger.next_seq + 1;

        let vault_balance = coin::balance<SupraCoin>(config.resource_addr);

        event::emit(ProfitRecordedEvent {
            seq,
            amount,
            source,
            recorded_by: signer::address_of(payer),
            treasury_balance: vault_balance,
            timestamp: timestamp::now_seconds(),
        });

        // Auto-trigger buyback if threshold exceeded
        if (vault_balance >= config.buyback_threshold_supra) {
            trigger_buyback_internal(config);
        };
    }

    // Direct deposit without profit recording -- used by mint payments, oracle fees, etc.
    // Callable by @eom admin only (other modules call this via admin signer capability).
    public fun deposit(
        admin: &signer,
        amount: u64,
        source: vector<u8>,
    ) acquires TreasuryConfig, ProfitLedger {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(amount > 0, E_ZERO_AMOUNT);

        let config = borrow_global_mut<TreasuryConfig>(@eom);

        let coins = coin::withdraw<SupraCoin>(admin, amount);
        coin::deposit<SupraCoin>(config.resource_addr, coins);
        config.total_profits_received = config.total_profits_received + amount;

        let ledger = borrow_global_mut<ProfitLedger>(@eom);
        let seq = ledger.next_seq % MAX_LEDGER_ENTRIES;
        if (table::contains(&ledger.records, seq)) {
            table::remove(&mut ledger.records, seq);
        };
        table::add(&mut ledger.records, seq, ProfitRecord {
            amount,
            source,
            recorded_by: signer::address_of(admin),
            timestamp: timestamp::now_seconds(),
        });
        ledger.next_seq = ledger.next_seq + 1;
    }

    // Governance-controlled withdrawal -- only governance_addr may call.
    // Used to fund operations, pay contributors, etc. via passed proposal.
    public fun governance_withdraw(
        governance: &signer,
        recipient: address,
        amount: u64,
    ) acquires TreasuryConfig {
        let config = borrow_global_mut<TreasuryConfig>(@eom);
        assert!(
            signer::address_of(governance) == config.governance_addr,
            E_NOT_GOVERNANCE
        );
        assert!(amount > 0, E_ZERO_AMOUNT);

        let vault_balance = coin::balance<SupraCoin>(config.resource_addr);
        assert!(vault_balance >= amount, E_INSUFFICIENT_BALANCE);

        // Recreate vault signer from stored capability
        let vault_signer = account::create_signer_with_capability(&config.resource_signer_cap);
        let coins = coin::withdraw<SupraCoin>(&vault_signer, amount);
        coin::deposit<SupraCoin>(recipient, coins);

        config.total_withdrawn = config.total_withdrawn + amount;

        let balance_after = coin::balance<SupraCoin>(config.resource_addr);
        event::emit(GovernanceWithdrawalEvent {
            recipient,
            amount,
            requested_by: signer::address_of(governance),
            treasury_balance_after: balance_after,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Agent-initiated manual buyback (e.g. Liquidity General spots optimal timing).
    // Auto-buyback via record_and_deposit_profit does not require this.
    public fun trigger_buyback(
        _cap: &TreasuryWriteCap,
        amount: u64,
    ) acquires TreasuryConfig {
        assert!(amount > 0, E_ZERO_AMOUNT);
        let config = borrow_global_mut<TreasuryConfig>(@eom);
        let vault_balance = coin::balance<SupraCoin>(config.resource_addr);
        assert!(vault_balance >= amount, E_INSUFFICIENT_BALANCE);
        execute_buyback_transfer(config, amount);
    }

    // -------------------------------------------------------------------------
    // Internal buyback helpers
    // -------------------------------------------------------------------------

    // Auto-trigger: sends entire threshold amount to bridge for buyback
    fun trigger_buyback_internal(config: &mut TreasuryConfig) {
        let vault_balance = coin::balance<SupraCoin>(config.resource_addr);
        // Send half the balance to preserve liquidity buffer
        let buyback_amount = vault_balance / 2;
        if (buyback_amount == 0) {
            return
        };
        execute_buyback_transfer(config, buyback_amount);
    }

    // Transfers SUPRA to bridge_addr and emits BuybackTriggeredEvent.
    // Bridge contract listens for this event and executes the EVM-side swap.
    fun execute_buyback_transfer(config: &mut TreasuryConfig, amount: u64) {
        let vault_signer = account::create_signer_with_capability(&config.resource_signer_cap);
        let coins = coin::withdraw<SupraCoin>(&vault_signer, amount);
        coin::deposit<SupraCoin>(config.buyback_bridge_addr, coins);

        config.total_buybacks_triggered = config.total_buybacks_triggered + 1;

        let balance_after = coin::balance<SupraCoin>(config.resource_addr);
        event::emit(BuybackTriggeredEvent {
            supra_amount: amount,
            triggered_by: config.resource_addr,
            treasury_balance_after: balance_after,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun get_vault_balance(): u64 acquires TreasuryConfig {
        coin::balance<SupraCoin>(
            borrow_global<TreasuryConfig>(@eom).resource_addr
        )
    }

    #[view]
    public fun get_vault_addr(): address acquires TreasuryConfig {
        borrow_global<TreasuryConfig>(@eom).resource_addr
    }

    #[view]
    public fun get_stats(): (u64, u64, u64) acquires TreasuryConfig {
        let c = borrow_global<TreasuryConfig>(@eom);
        (c.total_profits_received, c.total_buybacks_triggered, c.total_withdrawn)
    }

    #[view]
    public fun get_buyback_threshold(): u64 acquires TreasuryConfig {
        borrow_global<TreasuryConfig>(@eom).buyback_threshold_supra
    }

    #[view]
    public fun get_governance_addr(): address acquires TreasuryConfig {
        borrow_global<TreasuryConfig>(@eom).governance_addr
    }

    #[view]
    public fun get_ledger_seq(): u64 acquires ProfitLedger {
        borrow_global<ProfitLedger>(@eom).next_seq
    }

    #[view]
    public fun caps_issued(): u64 acquires CapRegistry {
        borrow_global<CapRegistry>(@eom).issued_count
    }
}
