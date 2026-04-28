// EOM NFT Module -- Foundation Layer (Layer 0)
// Manages 256 Empire Share NFTs (transferable) and 8 NFA Agent NFTs (soulbound).
// All other EOM modules depend on this module for access control and object proofs.
module eom::eom_nft {

    use std::signer;
    use std::string::{Self, String};
    use std::vector;
    use std::option;
    use supra_framework::object::{Self, ConstructorRef};
    use supra_framework::timestamp;
    use supra_framework::event;
    use supra_framework::coin;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::account;
    use aptos_token_objects::collection;
    use aptos_token_objects::token;
    use aptos_std::smart_table::{Self, SmartTable};

    // -------------------------------------------------------------------------
    // Error codes (range 1000-1099)
    // -------------------------------------------------------------------------

    const E_NOT_ADMIN: u64 = 1000;              // caller is not the deployer/admin
    const E_MAX_SUPPLY_REACHED: u64 = 1001;     // all 256 Empire Shares already minted
    const E_AGENT_ALREADY_MINTED: u64 = 1002;   // this NFA agent ID was already minted
    const E_MINT_NOT_OPEN: u64 = 1004;          // public mint has not been opened yet
    const E_INVALID_AGENT_ID: u64 = 1005;       // agent_id must be 1-8
    const E_ALREADY_INITIALIZED: u64 = 1007;    // module already initialized
    const E_NOT_SHARE_OWNER: u64 = 1008;        // caller does not own the Empire Share object
    const E_COSMO_NOT_ENABLED: u64 = 1011;      // COSMO payment not yet enabled (bridge pending)
    const E_STAKING_LOCKED: u64 = 1012;         // staked shares cannot be transferred

    // -------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------

    const MAX_EMPIRE_SHARES: u64 = 256;
    const NFA_AGENT_COUNT: u8 = 8;

    const EMPIRE_COLLECTION_NAME: vector<u8> = b"EOM Empire Shares";
    const NFA_COLLECTION_NAME: vector<u8>    = b"EOM NFA Agents";

    const EMPIRE_COLLECTION_DESC: vector<u8> = b"256 Empire Share NFTs - Governance and Trading Access";
    const NFA_COLLECTION_DESC: vector<u8>    = b"8 NFA Agent NFTs - EOM Infrastructure (Soulbound)";

    const EMPIRE_BASE_URI: vector<u8> = b"https://eom.empire/shares/";
    const NFA_BASE_URI: vector<u8>    = b"https://eom.empire/agents/";

    // Seed for the module resource account (token creator)
    const MODULE_SIGNER_SEED: vector<u8> = b"eom_nft_creator_v1";

    // -------------------------------------------------------------------------
    // Capability to recreate the module resource account signer
    // Defined first -- referenced by all mint functions
    // -------------------------------------------------------------------------

    struct ModuleSignerCap has key {
        cap: account::SignerCapability,
        resource_addr: address,
    }

    // Issued once to eom_cosmo_bridge -- authorizes update_stake calls
    struct BridgeStakeCap has store {}

    // Tracks issuance so cap cannot be issued twice
    struct BridgeCapRegistry has key {
        issued: bool,
    }

    // -------------------------------------------------------------------------
    // Core NFT data structures
    // -------------------------------------------------------------------------

    // Stored at the object address of each Empire Share NFT
    struct EmpireShare has key {
        token_id: u64,           // sequential 1..=256
        minted_with_cosmo: bool, // false = minted with SUPRA
        mint_timestamp: u64,
        staked_cosmo: u64,       // $COSMO staked via this share (governance weight)
        is_staking: bool,
    }

    // Stored at the object address of each NFA Agent NFT (soulbound)
    struct NFAAgent has key {
        agent_id: u8,            // 1..=8
        agent_name: vector<u8>,
        agent_title: vector<u8>,
        deployed_at: u64,
    }

    // Refs for Empire Shares -- TransferRef stored (shares are transferable)
    struct EmpireShareRefs has key {
        burn_ref: token::BurnRef,
        transfer_ref: object::TransferRef,
        mutator_ref: token::MutatorRef,
    }

    // Refs for NFA Agents -- NO TransferRef stored (soulbound enforcement)
    struct NFAAgentRefs has key {
        burn_ref: token::BurnRef,
        mutator_ref: token::MutatorRef,
    }

    // Global collection and mint configuration stored under @eom
    struct CollectionConfig has key {
        mint_open: bool,
        cosmo_mint_enabled: bool, // false until bridge module is live
        minted_empire_shares: u64,
        nfa_minted: SmartTable<u8, address>, // agent_id -> object address
        supra_mint_price: u64,   // in Quants (1 SUPRA = 100_000_000)
        cosmo_mint_price: u64,   // in COSMO base units (set when bridge live)
        treasury_addr: address,  // receives mint payments
        next_token_id: u64,
    }

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    #[event]
    struct EmpireShareMintedEvent has drop, store {
        token_id: u64,
        owner: address,
        object_addr: address,
        paid_with_cosmo: bool,
        timestamp: u64,
    }

    #[event]
    struct NFAAgentMintedEvent has drop, store {
        agent_id: u8,
        agent_name: vector<u8>,
        object_addr: address,
        recipient: address,
        timestamp: u64,
    }

    #[event]
    struct StakeUpdatedEvent has drop, store {
        share_object_addr: address,
        owner: address,
        staked_cosmo: u64,
        is_staking: bool,
        timestamp: u64,
    }

    #[event]
    struct MintOpenedEvent has drop, store {
        supra_price: u64,
        timestamp: u64,
    }

    #[event]
    struct NFAUriUpdatedEvent has drop, store {
        agent_id: u8,
        object_addr: address,
        new_uri: String,
        timestamp: u64,
    }

    // -------------------------------------------------------------------------
    // Initialization -- runs automatically on first publish
    // -------------------------------------------------------------------------

    fun init_module(admin: &signer) {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(!exists<ModuleSignerCap>(@eom), E_ALREADY_INITIALIZED);

        // Create the module resource account that will own all collections and tokens.
        // This account is the canonical token creator for EOM.
        let (resource_signer, cap) = account::create_resource_account(
            admin,
            MODULE_SIGNER_SEED,
        );
        let resource_addr = signer::address_of(&resource_signer);

        move_to(admin, ModuleSignerCap { cap, resource_addr });

        // Store global config -- treasury_addr set to @eom temporarily,
        // updated in deployment phase 4 via set_treasury_addr
        move_to(admin, CollectionConfig {
            mint_open: false,
            cosmo_mint_enabled: false,
            minted_empire_shares: 0,
            nfa_minted: smart_table::new<u8, address>(),
            supra_mint_price: 10_000_000_000, // 100 SUPRA default
            cosmo_mint_price: 0,
            treasury_addr: @eom,
            next_token_id: 1,
        });

        move_to(admin, BridgeCapRegistry { issued: false });

        // Create both collections using the resource account signer
        collection::create_fixed_collection(
            &resource_signer,
            string::utf8(EMPIRE_COLLECTION_DESC),
            MAX_EMPIRE_SHARES,
            string::utf8(EMPIRE_COLLECTION_NAME),
            option::none(),
            string::utf8(EMPIRE_BASE_URI),
        );

        collection::create_fixed_collection(
            &resource_signer,
            string::utf8(NFA_COLLECTION_DESC),
            (NFA_AGENT_COUNT as u64),
            string::utf8(NFA_COLLECTION_NAME),
            option::none(),
            string::utf8(NFA_BASE_URI),
        );
    }

    // -------------------------------------------------------------------------
    // Admin configuration
    // -------------------------------------------------------------------------

    // Open public mint (deployment Phase 6)
    public entry fun open_public_mint(
        admin: &signer,
        supra_price: u64,
    ) acquires CollectionConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<CollectionConfig>(@eom);
        config.mint_open = true;
        config.supra_mint_price = supra_price;
        event::emit(MintOpenedEvent {
            supra_price,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Set treasury address (deployment Phase 4)
    public entry fun set_treasury_addr(admin: &signer, treasury: address) acquires CollectionConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<CollectionConfig>(@eom).treasury_addr = treasury;
    }

    // Enable COSMO payments once bridge module is live
    public entry fun enable_cosmo_mint(
        admin: &signer,
        cosmo_price: u64,
    ) acquires CollectionConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<CollectionConfig>(@eom);
        config.cosmo_mint_enabled = true;
        config.cosmo_mint_price = cosmo_price;
    }

    // Update SUPRA mint price (governance can call via applied proposal)
    public entry fun set_supra_mint_price(admin: &signer, price: u64) acquires CollectionConfig {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        borrow_global_mut<CollectionConfig>(@eom).supra_mint_price = price;
    }

    // -------------------------------------------------------------------------
    // Empire Share minting (public)
    // -------------------------------------------------------------------------

    // Mint an Empire Share paying with SUPRA
    public entry fun mint_empire_share_with_supra(
        buyer: &signer,
    ) acquires CollectionConfig, ModuleSignerCap {
        let config = borrow_global_mut<CollectionConfig>(@eom);
        assert!(config.mint_open, E_MINT_NOT_OPEN);
        assert!(config.minted_empire_shares < MAX_EMPIRE_SHARES, E_MAX_SUPPLY_REACHED);

        let payment = coin::withdraw<SupraCoin>(buyer, config.supra_mint_price);
        coin::deposit<SupraCoin>(config.treasury_addr, payment);

        let buyer_addr = signer::address_of(buyer);
        let token_id   = config.next_token_id;
        config.next_token_id         = config.next_token_id + 1;
        config.minted_empire_shares  = config.minted_empire_shares + 1;

        let obj_addr = mint_empire_share_internal(buyer_addr, token_id, false);

        event::emit(EmpireShareMintedEvent {
            token_id,
            owner: buyer_addr,
            object_addr: obj_addr,
            paid_with_cosmo: false,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Mint an Empire Share with $COSMO -- payment verified + collected by bridge module,
    // which calls this function using the @eom admin signer capability
    public entry fun mint_empire_share_with_cosmo(
        bridge_or_admin: &signer,
        recipient: address,
    ) acquires CollectionConfig, ModuleSignerCap {
        assert!(signer::address_of(bridge_or_admin) == @eom, E_NOT_ADMIN);
        let config = borrow_global_mut<CollectionConfig>(@eom);
        assert!(config.mint_open, E_MINT_NOT_OPEN);
        assert!(config.cosmo_mint_enabled, E_COSMO_NOT_ENABLED);
        assert!(config.minted_empire_shares < MAX_EMPIRE_SHARES, E_MAX_SUPPLY_REACHED);

        let token_id = config.next_token_id;
        config.next_token_id        = config.next_token_id + 1;
        config.minted_empire_shares = config.minted_empire_shares + 1;

        let obj_addr = mint_empire_share_internal(recipient, token_id, true);

        event::emit(EmpireShareMintedEvent {
            token_id,
            owner: recipient,
            object_addr: obj_addr,
            paid_with_cosmo: true,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Internal: create the Empire Share object at recipient address
    fun mint_empire_share_internal(
        recipient: address,
        token_id: u64,
        minted_with_cosmo: bool,
    ): address acquires ModuleSignerCap {
        let creator = get_module_signer();

        let token_name = build_share_name(token_id);
        let token_uri  = build_share_uri(token_id);

        let constructor_ref: ConstructorRef = token::create(
            &creator,
            string::utf8(EMPIRE_COLLECTION_NAME),
            string::utf8(b"EOM Empire Share NFT"),
            token_name,
            option::none(),
            token_uri,
        );

        let obj_signer    = object::generate_signer(&constructor_ref);
        let transfer_ref  = object::generate_transfer_ref(&constructor_ref);
        let burn_ref      = token::generate_burn_ref(&constructor_ref);
        let mutator_ref   = token::generate_mutator_ref(&constructor_ref);

        // Transfer to buyer/recipient
        let linear_ref = object::generate_linear_transfer_ref(&transfer_ref);
        object::transfer_with_ref(linear_ref, recipient);

        // Store share data
        move_to(&obj_signer, EmpireShare {
            token_id,
            minted_with_cosmo,
            mint_timestamp: timestamp::now_seconds(),
            staked_cosmo: 0,
            is_staking: false,
        });

        // Store refs -- TransferRef kept so shares remain transferable
        move_to(&obj_signer, EmpireShareRefs {
            burn_ref,
            transfer_ref,
            mutator_ref,
        });

        object::address_from_constructor_ref(&constructor_ref)
    }

    // -------------------------------------------------------------------------
    // NFA Agent minting (admin only -- soulbound)
    // -------------------------------------------------------------------------

    // Mint a single NFA Agent NFT, permanently locked at recipient (agent resource account)
    public entry fun mint_nfa_agent(
        admin: &signer,
        agent_id: u8,
        agent_name: vector<u8>,
        agent_title: vector<u8>,
        recipient: address,
    ) acquires CollectionConfig, ModuleSignerCap {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(agent_id >= 1 && agent_id <= NFA_AGENT_COUNT, E_INVALID_AGENT_ID);

        let config = borrow_global_mut<CollectionConfig>(@eom);
        assert!(
            !smart_table::contains(&config.nfa_minted, agent_id),
            E_AGENT_ALREADY_MINTED
        );

        let name_copy  = agent_name;
        let obj_addr   = mint_nfa_agent_soulbound(agent_id, agent_name, agent_title, recipient);

        smart_table::add(&mut config.nfa_minted, agent_id, obj_addr);

        event::emit(NFAAgentMintedEvent {
            agent_id,
            agent_name: name_copy,
            object_addr: obj_addr,
            recipient,
            timestamp: timestamp::now_seconds(),
        });
    }

    // Soulbound mint -- TransferRef is disabled and dropped, never stored anywhere
    fun mint_nfa_agent_soulbound(
        agent_id: u8,
        agent_name: vector<u8>,
        agent_title: vector<u8>,
        recipient: address,
    ): address acquires ModuleSignerCap {
        let creator = get_module_signer();

        let token_name = build_agent_name(agent_id, agent_name);
        let token_uri  = build_agent_uri(agent_id);

        let constructor_ref: ConstructorRef = token::create(
            &creator,
            string::utf8(NFA_COLLECTION_NAME),
            string::utf8(b"EOM NFA Agent (Soulbound)"),
            token_name,
            option::none(),
            token_uri,
        );

        let obj_signer   = object::generate_signer(&constructor_ref);
        let transfer_ref = object::generate_transfer_ref(&constructor_ref);

        // One-time placement to the agent module's resource account
        let linear_ref = object::generate_linear_transfer_ref(&transfer_ref);
        object::transfer_with_ref(linear_ref, recipient);

        // Permanently disable all future transfers
        // transfer_ref is NOT stored -- dropping it here completes the soulbound lock
        object::disable_ungated_transfer(&transfer_ref);

        // Store agent data
        move_to(&obj_signer, NFAAgent {
            agent_id,
            agent_name,
            agent_title,
            deployed_at: timestamp::now_seconds(),
        });

        // Store burn_ref + mutator_ref (URI updates via update_nfa_uri)
        let burn_ref    = token::generate_burn_ref(&constructor_ref);
        let mutator_ref = token::generate_mutator_ref(&constructor_ref);
        move_to(&obj_signer, NFAAgentRefs { burn_ref, mutator_ref });

        object::address_from_constructor_ref(&constructor_ref)
    }

    // Update the token URI of a minted NFA Agent (admin only)
    public entry fun update_nfa_uri(
        admin: &signer,
        agent_id: u8,
        uri: String,
    ) acquires CollectionConfig, NFAAgent, NFAAgentRefs {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        assert!(agent_id >= 1 && agent_id <= NFA_AGENT_COUNT, E_INVALID_AGENT_ID);

        let obj_addr = *smart_table::borrow(
            &borrow_global<CollectionConfig>(@eom).nfa_minted,
            agent_id,
        );

        let refs = borrow_global<NFAAgentRefs>(obj_addr);
        token::set_uri(&refs.mutator_ref, uri);

        let agent_id_copy = agent_id;
        event::emit(NFAUriUpdatedEvent {
            agent_id: agent_id_copy,
            object_addr: obj_addr,
            new_uri: uri,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // Transfer (Empire Shares -- respects staking lock)
    // -------------------------------------------------------------------------

    public entry fun transfer_empire_share(
        from: &signer,
        share_obj_addr: address,
        to: address,
    ) acquires EmpireShare, EmpireShareRefs {
        let share_obj = object::address_to_object<EmpireShare>(share_obj_addr);
        assert!(object::owner(share_obj) == signer::address_of(from), E_NOT_SHARE_OWNER);

        let share = borrow_global<EmpireShare>(share_obj_addr);
        assert!(!share.is_staking, E_STAKING_LOCKED);

        let refs      = borrow_global<EmpireShareRefs>(share_obj_addr);
        let linear_ref = object::generate_linear_transfer_ref(&refs.transfer_ref);
        object::transfer_with_ref(linear_ref, to);
    }

    // -------------------------------------------------------------------------
    // Staking integration -- called by eom_cosmo_bridge
    // -------------------------------------------------------------------------

    // Issue BridgeStakeCap to eom_cosmo_bridge (called once during bridge init_module)
    public fun issue_bridge_stake_cap(admin: &signer): BridgeStakeCap acquires BridgeCapRegistry {
        assert!(signer::address_of(admin) == @eom, E_NOT_ADMIN);
        let registry = borrow_global_mut<BridgeCapRegistry>(@eom);
        assert!(!registry.issued, E_ALREADY_INITIALIZED);
        registry.issued = true;
        BridgeStakeCap {}
    }

    // Update staked $COSMO on an Empire Share for governance weight tracking.
    // Requires BridgeStakeCap -- only eom_cosmo_bridge holds one.
    public fun update_stake(
        _cap: &BridgeStakeCap,
        share_obj_addr: address,
        new_staked_amount: u64,
        is_staking: bool,
    ) acquires EmpireShare {

        let share = borrow_global_mut<EmpireShare>(share_obj_addr);
        share.staked_cosmo = new_staked_amount;
        share.is_staking   = is_staking;

        let owner = object::owner(object::address_to_object<EmpireShare>(share_obj_addr));
        event::emit(StakeUpdatedEvent {
            share_object_addr: share_obj_addr,
            owner,
            staked_cosmo: new_staked_amount,
            is_staking,
            timestamp: timestamp::now_seconds(),
        });
    }

    // -------------------------------------------------------------------------
    // View functions
    // -------------------------------------------------------------------------

    #[view]
    public fun get_empire_share(share_obj_addr: address): (u64, bool, u64, u64, bool) acquires EmpireShare {
        let s = borrow_global<EmpireShare>(share_obj_addr);
        (s.token_id, s.minted_with_cosmo, s.mint_timestamp, s.staked_cosmo, s.is_staking)
    }

    public fun nfa_agent_exists(obj_addr: address): bool {
        exists<NFAAgent>(obj_addr)
    }

    #[view]
    public fun get_nfa_agent(agent_obj_addr: address): (u8, vector<u8>, vector<u8>, u64) acquires NFAAgent {
        let a = borrow_global<NFAAgent>(agent_obj_addr);
        (a.agent_id, a.agent_name, a.agent_title, a.deployed_at)
    }

    #[view]
    public fun get_mint_status(): (bool, bool, u64, u64, u64) acquires CollectionConfig {
        let c = borrow_global<CollectionConfig>(@eom);
        (c.mint_open, c.cosmo_mint_enabled, c.minted_empire_shares, c.supra_mint_price, c.cosmo_mint_price)
    }

    #[view]
    public fun get_minted_count(): u64 acquires CollectionConfig {
        borrow_global<CollectionConfig>(@eom).minted_empire_shares
    }

    #[view]
    public fun remaining_supply(): u64 acquires CollectionConfig {
        MAX_EMPIRE_SHARES - borrow_global<CollectionConfig>(@eom).minted_empire_shares
    }

    #[view]
    public fun is_nfa_minted(agent_id: u8): bool acquires CollectionConfig {
        smart_table::contains(&borrow_global<CollectionConfig>(@eom).nfa_minted, agent_id)
    }

    #[view]
    public fun get_nfa_object_addr(agent_id: u8): address acquires CollectionConfig {
        *smart_table::borrow(&borrow_global<CollectionConfig>(@eom).nfa_minted, agent_id)
    }

    #[view]
    public fun is_empire_share_owner(owner: address, share_obj_addr: address): bool {
        object::owner(object::address_to_object<EmpireShare>(share_obj_addr)) == owner
    }

    #[view]
    public fun get_staked_cosmo(share_obj_addr: address): u64 acquires EmpireShare {
        borrow_global<EmpireShare>(share_obj_addr).staked_cosmo
    }

    #[view]
    public fun get_module_resource_addr(): address acquires ModuleSignerCap {
        borrow_global<ModuleSignerCap>(@eom).resource_addr
    }

    // -------------------------------------------------------------------------
    // Internal helpers
    // -------------------------------------------------------------------------

    // Reconstruct the module resource account signer from stored capability
    fun get_module_signer(): signer acquires ModuleSignerCap {
        let cap_ref = borrow_global<ModuleSignerCap>(@eom);
        account::create_signer_with_capability(&cap_ref.cap)
    }

    // "Empire Share #001"
    fun build_share_name(token_id: u64): String {
        let name = string::utf8(b"Empire Share #");
        string::append(&mut name, u64_to_padded_string(token_id, 3));
        name
    }

    // base_uri + token_id
    fun build_share_uri(token_id: u64): String {
        let uri = string::utf8(EMPIRE_BASE_URI);
        string::append(&mut uri, u64_to_string(token_id));
        uri
    }

    // "NFA #1 - Kahless"
    fun build_agent_name(agent_id: u8, agent_name: vector<u8>): String {
        let name = string::utf8(b"NFA #");
        string::append(&mut name, u64_to_string((agent_id as u64)));
        string::append(&mut name, string::utf8(b" - "));
        string::append(&mut name, string::utf8(agent_name));
        name
    }

    // base_uri + agent_id
    fun build_agent_uri(agent_id: u8): String {
        let uri = string::utf8(NFA_BASE_URI);
        string::append(&mut uri, u64_to_string((agent_id as u64)));
        uri
    }

    // Minimal u64 -> String (no stdlib formatter on Supra Move)
    fun u64_to_string(n: u64): String {
        if (n == 0) {
            return string::utf8(b"0")
        };
        let bytes: vector<u8> = vector::empty();
        let val = n;
        while (val > 0) {
            let digit = val % 10;
            vector::push_back(&mut bytes, (48 + digit as u8));
            val = val / 10;
        };
        vector::reverse(&mut bytes);
        string::utf8(bytes)
    }

    // Zero-padded u64 -> String (e.g. width=3: 1 -> "001")
    fun u64_to_padded_string(n: u64, width: u64): String {
        let raw     = u64_to_string(n);
        let raw_len = string::length(&raw);
        if (raw_len >= width) {
            return raw
        };
        let padding: vector<u8> = vector::empty();
        let pad_count = width - raw_len;
        let i = 0u64;
        while (i < pad_count) {
            vector::push_back(&mut padding, 48u8);
            i = i + 1;
        };
        let result = string::utf8(padding);
        string::append(&mut result, raw);
        result
    }
}
