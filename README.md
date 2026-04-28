# Empire of Minds — Move Stack v1

> ## ⚠️ ARCHIVED — DO NOT USE
>
> Diese Codebase wurde am **2026-04-23** eingemottet und wird nicht weiterentwickelt, nicht deployed und nicht produktiv genutzt.
>
> **Begründung:** Strategischer Pivot von externer Off-Chain-Architektur auf den nativen Supra-Stack mit AutoFi/OVC. Externe Execution-Layer sind auf SupraEVM strukturell unterlegen.
>
> **Bekannte Bugs:** Zwei kritische Findings (mint_empire_share_with_cosmo ohne Debit, credit_cosmo ohne Replay-Schutz) — Details siehe [`LESSONS_LEARNED.md`](./LESSONS_LEARNED.md).
>
> **Für aktive Entwicklung:** Siehe das neue native Stack-Repository.

---

## Was war Empire of Minds?

Ursprüngliches Move-Konzept für die $COSMO/CosmoClaw-Architektur:

- **8 soulbound NFA Agents** in 4 Clustern (Kahless, Gov.Architect, Arbiter, Oracle Node, Liquidity General, Liquidator, Strategist, Keeper)
- **256 Empire Share NFTs** als Identity-Layer für Governance und Access-Control
- **Treasury, Oracle, Trading, Governance, Cosmo-Bridge** als Foundation-Module
- **Atmos DEX** als geplante Trading-Integration (Stub-Status, nie live)

## Warum eingemottet?

Die Supra OVC-Dokumentation ("The SupraEVM Advantage") zeigt, dass native AutoFi atomare Execution, MEV-Resistenz und 100% Fee-Retention auf Protokoll-Layer liefert — Eigenschaften, die externe Execution-Stacks nicht erreichen können. Damit ist die ursprüngliche Drei-Komponenten-Brücken-Architektur (Empire ↔ COSMO ↔ CosmoClaw EVM) strukturell unterlegen.

Eine Codex-Audit-Runde am 2026-04-28 hat zusätzlich zwei kritische Bugs verifiziert, die den Pivot auch aus Sicherheitsperspektive rechtfertigen.

## Was bleibt

- **Lore-Schicht** (Kahless, Mythyros, EOM-8-Agenten als narrative Entitäten) → bleibt für Brand und Community
- **Bewährte Pattern** (Status-vor-Dispatch, Capability-Authority, Resource-Account-Treasury) → werden in den nativen Stack übernommen
- **Anti-Pattern-Lehren** → dokumentiert in `LESSONS_LEARNED.md`

## Repository-Struktur (Stand Archivierung)

```
empire_of_minds/
├── Move.toml
├── LESSONS_LEARNED.md     ← Post-Mortem und Anti-Pattern-Lehren
├── README.md              ← diese Datei
└── sources/
    ├── eom_nft.move
    ├── eom_treasury.move
    ├── eom_oracle.move
    ├── eom_trading.move
    ├── eom_cosmo_bridge.move
    ├── eom_governance.move
    └── agents/
        ├── agent_arbiter.move
        ├── agent_gov_architect.move
        ├── agent_kahless.move
        ├── agent_keeper.move
        ├── agent_liquidator.move
        ├── agent_liquidity_general.move
        ├── agent_oracle_node.move
        └── agent_strategist.move
```

## Git-Tag

Der finale Stand ist mit `v1.0-archived` getaggt.

---

*Letzte Aktualisierung: 2026-04-28*
