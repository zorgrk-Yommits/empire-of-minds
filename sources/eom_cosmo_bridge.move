// EOM COSMO Bridge Module -- Layer 2
// Move-side receiver for $COSMO bridged from SupraEVM.
// Tracks credited COSMO balances, manages the staking pool,
// and triggers Treasury buybacks when staking conditions are met.
//
// Bridge model: admin-attested transfers.
// A trusted bridge admin confirms EVM->Move transfers by calling credit_cosmo.
// Move->EVM transfers are initiated via debit_cosmo and fulfilled off-chain.
// This model is used because standardized Move<->EVM bridge protocols
// on Supra are not yet finalized.
module eom::eom_cosmo_bridge {

    use std::signer;
    use std::vector;
    use supra_framework::account;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::event;
    use supra_framework::timestamp;
    use aptos_std::smart_table::{Self, SmartTable};
    use eom::eom_nft::{Self, BridgeStakeCap};
    use eom::eom_treasury;

    // -------------------------------------------------------------------------
    // Error codes (range 1600-1699)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1600;              // caller is not @eom admin
    const E_NOT_BRIDGE_ADMIN: u64 = 1601;       // caller is not the designated bridge admin
    const E_ALREADY_INITIALIZED: u64 = 1602;    // init_module already ran
    const E_INSUFFICIENT_COSMO: u64 = 1603;     // credited COSMO balance too low
    const E_ZERO_AMOUNT: u64 = 1604;            // amount must be > 0
    const E_NOT_STAKING: u64 = 1605;            // no active stake position to unstake
    const E_ALREADY_STAKING: u64 = 1606;        // address already has an active stake
    const E_SHARE_REQUIRED: u64 = 1607;         // staking requires an Empire Share NFT
    const E_STAKE_AMOUNT_TOO_HIGH: u64 = 1608;  // stake amount exceeds credited balance
    const E_BRIDGE_PAUSED: u64 = 1609;          // bridge is temporarily paused

    // -------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------

    // Annual yield in basis points (e.g. 1500 = 15%)
    const DEFAULT_APY_BPS: u64 = 1500;

    // Reward calculation period in seconds (1 year = 31536000s)
    const SECONDS_PER_YEAR: u64 = 31536000;

    // Minimum stake to qualify for rewards (100 COSMO = 100_000_000 base units at 6 decimals)
    const MIN_STAKE_FOR_REWARDS: u64 = 100_000_000;

    // Buyback allocation: percentage of staking fees sent to treasury for buyback
    // 20% of all bridge fees trigger buybacks
    const BUYBACK_FEE_BPS: u64 = 2000;

    // -------------------------------------------------------------------------
    // Core data structures
    // -------------------------------------------------------------------------

    // Global bridge and staking configuration
    struct BridgeConfig has key {
        // Access control
        bridge_admin: address,   // trusted multisig that confirms EVM->Move transfers
        is_paused: bool,         // emergency pause

        // Staking parameters
        apy_bps: u64,            // annual yield in basis points
        total_staked_cosmo: u64, // sum of all active stake positions

        // Treasury integration
        treasury_write_cap: eom_treasury::TreasuryWriteCap,

        // Stake capability for updating NFT governance weights
        bridge_stake_cap: BridgeStakeCap,

        // Counters
        total_bridged_in: u64,
        total_bridged_out: u64,
        total_rewards_distributed: u64,
    }

    // Per-address credited COSMO balance (not a native Move coin)
    // Stored as a global registry under @eom for gas efficiency
    struct CosmoBalances has key {
        balances: SmartTable<address, u64>,  // address -> credited COSMO
        total_supply_on_move: u64,           // total COSMO credited on Move side
    }

    // Per-address staking position
    struct StakePosition has store, drop {
        amount_staked: u64,
        stake_timestamp: u64,
        last_claim_timestamp: u64,
        share_obj_addr: address,  // Empire Share NFT linked to this stake
    }

    // Registry of all staking positions
    struct StakingRegistry has key {
        positions: SmartTable<address, StakePosition>,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct BridgeInEvent has drop, store {
        recipient: address,
        amount: u64,
        source_evm_tx: vector<u8>,  // EVM transaction hash as bytes
        new_balance: u64,
        timestamp: u64,
    }

    #[event]
    struct BridgeOutEvent has drop, store {
        sender: address,
        amount: u64,
        evm_recipient: vector<u8>,  // EVM address as bytes
        remaining_balance: u64,
        timestamp: u64,
    }

    #[event]
    struct StakeCreatedEvent has drop, store {
        staker: address,
        amount: u64,
        share_obj_addr: address,
        apy_bps: u64,
        timestamp: u64,
    }

    #[event]
    struct UnstakeEvent has drop, store {
        staker: address,
        amount_unstaked: u64,
        rewards_claimed: u64,
        share_obj_addr: address,
        timestamp: u64,
    }

    #[event]
    struct RewardsClaimedEvent has drop, store {
        staker: address,
        rewards: u64,
        new_balance: u64,
        timestamp: u64,
    }

    #[event]
    struct BuybackTriggeredEvent has drop, store {
        supra_amount: u64,
        triggered_by: address,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization -- runs automatically on first publish
    // -------------------------------------------------------------------------

    fun init_module(admin: &signer) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);

        // Acquire capabilities from dependent modules
        let treasury_write_cap = eom_treasury::issue_write_cap(admin);
        let bridge_stake_cap   = eom_nft::issue_bridge_stake_cap(admin);

        move_to(admin, BridgeConfig {
            bridge_admin: signer::address_of(admin), // updated to multisig in production
            is_paused: false,
            apy_bps: DEFAULT_APY_BPS,
            total_staked_cosmo: 0,
            treasury_write_cap,
            bridge_stake_cap,
            total_bridged_in: 0,
            total_bridged_out: 0,
            total_rewards_distributed: 0,
        });

        move_to(admin, CosmoBalances {
            balances: smart_table::new<address, u64>(),
            total_supply_on_move: 0,
        });

        move_to(admin, StakingRegistry {
            positions: smart_table::new<address, StakePosition>(),
        });
    }

    // -------------------------------------------------------------------------
    // Admin configuration
    // -------------------------------------------------------------------------

    // Transfer bridge admin role to a multisig address
    public entry fun set_bridge_admin(admin: &signer, new_admin: address) acquires BridgeConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<BridgeConfig>(@eom).bridge_admin = new_admin;
    }

    // Emergency pause/unpause the bridge
    public entry fun set_paused(admin: &signer, paused: bool) acquires BridgeConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<BridgeConfig>(@eom).is_paused = paused;
    }

    // Update APY (governance applies via proposal)
    public entry fun set_apy(admin: &signer, apy_bps: u64) acquires BridgeConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<BridgeConfig>(@eom).apy_bps = apy_bps;
    }

    // -------------------------------------------------------------------------
    // Bridge operations (bridge_admin only)
    // -------------------------------------------------------------------------

    // Credit COSMO to a recipient after confirming the EVM->Move transfer.
    // Called by the bridge admin when an EVM lock transaction is confirmed.
    public entry fun credit_cosmo(
        bridge_admin: &signer,
        recipient: address,
        amount: u64,
        source_evm_tx: vector<u8>,
    ) acquires BridgeConfig, CosmoBalances {
        let config = borrow_global_mut<BridgeConfig>(@eom);
        assert!(signer::address_of(bridge_admin) == config.bridge_admin, E_NOT_BRIDGE_ADMIN);
        assert!(!config.is_paused, E_BRIDGE_PAUSED);
        assert!(amount > 0, E_ZERO_AMOUNT);

        let balances = borrow_global_mut<CosmoBalances>(@eom);

        let current = if (smart_table::contains(&balances.balances, recipient)) {
            *smart_table::borrow(&balances.balances, recipient)
        } else {
            0
        };

        let new_balance = current + amount;
        if (smart_table::contains(&balances.balances, recipient)) {
            *smart_table::borrow_mut(&mut balances.balances, recipient) = new_balance;
        } else {
            smart_table::add(&mut balances.balances, recipient, new_balance);
        };

        balances.total_supply_on_move = balances.total_supply_on_move + amount;
        config.total_bridged_in = config.total_bridged_in + amount;

        event::emit(BridgeInEvent {
            recipient,
            amount,
            source_evm_tx,
            new_balance,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Initiate a Move->EVM transfer by burning credited balance.
    // The bridge admin monitors BridgeOutEvent and releases funds on EVM.
    public entry fun debit_cosmo(
        sender: &signer,
        amount: u64,
        evm_recipient: vector<u8>,
    ) acquires BridgeConfig, CosmoBalances {
        let config = borrow_global<BridgeConfig>(@eom);
        assert!(!config.is_paused, E_BRIDGE_PAUSED);
        assert!(amount > 0, E_ZERO_AMOUNT);

        let sender_addr = signer::address_of(sender);
        let balances    = borrow_global_mut<CosmoBalances>(@eom);

        assert!(smart_table::contains(&balances.balances, sender_addr), E_INSUFFICIENT_COSMO);
        let current = *smart_table::borrow(&balances.balances, sender_addr);
        assert!(current >= amount, E_INSUFFICIENT_COSMO);

        let remaining = current - amount;
        *smart_table::borrow_mut(&mut balances.balances, sender_addr) = remaining;
        balances.total_supply_on_move = balances.total_supply_on_move - amount;

        let config_mut = borrow_global_mut<BridgeConfig>(@eom);
        config_mut.total_bridged_out = config_mut.total_bridged_out + amount;

        event::emit(BridgeOutEvent {
            sender: sender_addr,
            amount,
            evm_recipient,
            remaining_balance: remaining,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Staking operations
    // -------------------------------------------------------------------------

    // Stake COSMO from credited balance.
    // Links the stake to an Empire Share NFT to update governance weight.
    public entry fun stake_cosmo(
        staker: &signer,
        amount: u64,
        share_obj_addr: address,
    ) acquires BridgeConfig, CosmoBalances, StakingRegistry {
        let staker_addr = signer::address_of(staker);
        assert!(amount > 0, E_ZERO_AMOUNT);

        // Verify caller owns the Empire Share
        assert!(
            eom_nft::is_empire_share_owner(staker_addr, share_obj_addr),
            E_SHARE_REQUIRED
        );

        let registry = borrow_global_mut<StakingRegistry>(@eom);
        assert!(
            !smart_table::contains(&registry.positions, staker_addr),
            E_ALREADY_STAKING
        );

        // Deduct from credited balance
        let balances = borrow_global_mut<CosmoBalances>(@eom);
        assert!(smart_table::contains(&balances.balances, staker_addr), E_INSUFFICIENT_COSMO);
        let current = *smart_table::borrow(&balances.balances, staker_addr);
        assert!(current >= amount, E_STAKE_AMOUNT_TOO_HIGH);
        *smart_table::borrow_mut(&mut balances.balances, staker_addr) = current - amount;

        // Create stake position
        let now = timestamp::now_seconds();
        smart_table::add(&mut registry.positions, staker_addr, StakePosition {
            amount_staked: amount,
            stake_timestamp: now,
            last_claim_timestamp: now,
            share_obj_addr,
        });

        // Update Empire Share governance weight
        let config = borrow_global<BridgeConfig>(@eom);
        eom_nft::update_stake(&config.bridge_stake_cap, share_obj_addr, amount, true);

        let config_mut = borrow_global_mut<BridgeConfig>(@eom);
        config_mut.total_staked_cosmo = config_mut.total_staked_cosmo + amount;

        event::emit(StakeCreatedEvent {
            staker: staker_addr,
            amount,
            share_obj_addr,
            apy_bps: config_mut.apy_bps,
            timestamp: now,
        });
    }

    // Unstake and claim all pending rewards in one call.
    public entry fun unstake_cosmo(staker: &signer) acquires BridgeConfig, CosmoBalances, StakingRegistry {
        let staker_addr = signer::address_of(staker);

        let registry = borrow_global_mut<StakingRegistry>(@eom);
        assert!(smart_table::contains(&registry.positions, staker_addr), E_NOT_STAKING);

        let position = smart_table::remove(&mut registry.positions, staker_addr);
        let StakePosition { amount_staked, stake_timestamp: _, last_claim_timestamp, share_obj_addr } = position;

        let config   = borrow_global<BridgeConfig>(@eom);
        let rewards  = compute_rewards(amount_staked, last_claim_timestamp, config.apy_bps);
        let total_return = amount_staked + rewards;

        // Return principal + rewards to credited balance
        let balances = borrow_global_mut<CosmoBalances>(@eom);
        let current = if (smart_table::contains(&balances.balances, staker_addr)) {
            *smart_table::borrow(&balances.balances, staker_addr)
        } else {
            0
        };
        let new_balance = current + total_return;
        if (smart_table::contains(&balances.balances, staker_addr)) {
            *smart_table::borrow_mut(&mut balances.balances, staker_addr) = new_balance;
        } else {
            smart_table::add(&mut balances.balances, staker_addr, new_balance);
        };
        balances.total_supply_on_move = balances.total_supply_on_move + rewards;

        // Clear governance weight on the Empire Share
        eom_nft::update_stake(&config.bridge_stake_cap, share_obj_addr, 0, false);

        let config_mut = borrow_global_mut<BridgeConfig>(@eom);
        config_mut.total_staked_cosmo        = config_mut.total_staked_cosmo - amount_staked;
        config_mut.total_rewards_distributed = config_mut.total_rewards_distributed + rewards;

        event::emit(UnstakeEvent {
            staker: staker_addr,
            amount_unstaked: amount_staked,
            rewards_claimed: rewards,
            share_obj_addr,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Claim pending rewards without unstaking.
    // Rewards are credited to the COSMO balance (not auto-compounded).
    public entry fun claim_rewards(staker: &signer) acquires BridgeConfig, CosmoBalances, StakingRegistry {
        let staker_addr = signer::address_of(staker);

        let registry = borrow_global_mut<StakingRegistry>(@eom);
        assert!(smart_table::contains(&registry.positions, staker_addr), E_NOT_STAKING);

        let position = smart_table::borrow_mut(&mut registry.positions, staker_addr);
        let config   = borrow_global<BridgeConfig>(@eom);
        let rewards  = compute_rewards(
            position.amount_staked,
            position.last_claim_timestamp,
            config.apy_bps,
        );

        position.last_claim_timestamp = timestamp::now_seconds();

        if (rewards == 0) {
            return
        };

        let balances = borrow_global_mut<CosmoBalances>(@eom);
        let current  = if (smart_table::contains(&balances.balances, staker_addr)) {
            *smart_table::borrow(&balances.balances, staker_addr)
        } else {
            0
        };
        let new_balance = current + rewards;
        if (smart_table::contains(&balances.balances, staker_addr)) {
            *smart_table::borrow_mut(&mut balances.balances, staker_addr) = new_balance;
        } else {
            smart_table::add(&mut balances.balances, staker_addr, new_balance);
        };
        balances.total_supply_on_move = balances.total_supply_on_move + rewards;

        let config_mut = borrow_global_mut<BridgeConfig>(@eom);
        config_mut.total_rewards_distributed = config_mut.total_rewards_distributed + rewards;

        event::emit(RewardsClaimedEvent {
            staker: staker_addr,
            rewards,
            new_balance,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Buyback integration
    // Called by Supra Automation daily to send bridge fees to treasury for buyback.
    // -------------------------------------------------------------------------

    public entry fun trigger_buyback_from_fees(
        automation_signer: &signer,
        supra_amount: u64,
    ) acquires BridgeConfig {
        // Only @eom admin or automation signer may call this
        assert!(signer::address_of(automation_signer) == @eom, E_NOT_ADMIN);
        assert!(supra_amount > 0, E_ZERO_AMOUNT);

        let config = borrow_global<BridgeConfig>(@eom);

        // Send SUPRA from @eom account to treasury via TreasuryWriteCap
        // Treasury will forward to buyback bridge
        eom_treasury::record_and_deposit_profit(
            &config.treasury_write_cap,
            automation_signer,
            supra_amount,
            b"bridge_buyback_fee",
        );

        event::emit(BuybackTriggeredEvent {
            supra_amount,
            triggered_by: signer::address_of(automation_signer),
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    // Simple linear reward calculation:
    //   rewards = staked * apy_bps * elapsed_seconds / (10000 * SECONDS_PER_YEAR)
    fun compute_rewards(
        staked: u64,
        last_claim: u64,
        apy_bps: u64,
    ): u64 {
        let now     = timestamp::now_seconds();
        if (now <= last_claim || staked < MIN_STAKE_FOR_REWARDS) {
            return 0
        };
        let elapsed = now - last_claim;
        // Use u128 for intermediate to avoid overflow
        let rewards = ((staked as u128) * (apy_bps as u128) * (elapsed as u128))
            / (10000u128 * (SECONDS_PER_YEAR as u128));
        (rewards as u64)
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun get_cosmo_balance(addr: address): u64 acquires CosmoBalances {
        let balances = borrow_global<CosmoBalances>(@eom);
        if (!smart_table::contains(&balances.balances, addr)) {
            return 0
        };
        *smart_table::borrow(&balances.balances, addr)
    }

    #[view]
    public fun get_total_supply_on_move(): u64 acquires CosmoBalances {
        borrow_global<CosmoBalances>(@eom).total_supply_on_move
    }

    #[view]
    public fun get_stake_position(addr: address): (u64, u64, u64, address) acquires StakingRegistry {
        let registry = borrow_global<StakingRegistry>(@eom);
        if (!smart_table::contains(&registry.positions, addr)) {
            return (0, 0, 0, @eom)
        };
        let p = smart_table::borrow(&registry.positions, addr);
        (p.amount_staked, p.stake_timestamp, p.last_claim_timestamp, p.share_obj_addr)
    }

    #[view]
    public fun get_pending_rewards(addr: address): u64 acquires BridgeConfig, StakingRegistry {
        let registry = borrow_global<StakingRegistry>(@eom);
        if (!smart_table::contains(&registry.positions, addr)) {
            return 0
        };
        let p      = smart_table::borrow(&registry.positions, addr);
        let config = borrow_global<BridgeConfig>(@eom);
        compute_rewards(p.amount_staked, p.last_claim_timestamp, config.apy_bps)
    }

    #[view]
    public fun get_bridge_stats(): (u64, u64, u64, u64, bool) acquires BridgeConfig {
        let c = borrow_global<BridgeConfig>(@eom);
        (c.total_bridged_in, c.total_bridged_out, c.total_staked_cosmo, c.total_rewards_distributed, c.is_paused)
    }

    #[view]
    public fun get_apy_bps(): u64 acquires BridgeConfig {
        borrow_global<BridgeConfig>(@eom).apy_bps
    }
}
