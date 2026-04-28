---
title: Lessons Learned — Empire of Minds (Move Stack v1)
status: archived
projekt: COSMO
tags: [post-mortem, move, audit, native-pivot, lessons-learned]
archived_at: 2026-04-28
---

# Lessons Learned — Empire of Minds (Move Stack v1)

> **Status:** Eingemottet. Diese Codebase wird nicht weiterentwickelt, nicht deployed und nicht produktiv genutzt. Sie dient ausschließlich als Referenz und Lehrmaterial für den nativen Neubau.

## 1. Kontext

Am **23. April 2026** wurde die strategische Entscheidung getroffen, $COSMO/CosmoClaw vom externen Off-Chain-Stack (Node.js-Monolith auf VPS, Polling, Drei-Komponenten-Brücken-Architektur) und der ursprünglich geplanten Move-Architektur dieses Repos auf den **nativen Supra-Stack mit AutoFi und OVC** umzustellen.

Auslöser: Die Supra-OVC-Dokumentation ("The SupraEVM Advantage") zeigt, dass Off-Chain-Bots, Polling-Layer und externe Execution-Engines auf SupraEVM strukturell unterlegen sind. Native AutoFi liefert atomare Execution, MEV-Resistenz und 100% Fee-Retention auf Protokoll-Layer — Eigenschaften, die externe Stacks nicht erreichen können.

Diese Codebase (`empire_of_minds`) wurde vor diesem Pivot entworfen und implementiert das ursprüngliche EOM-8-Agents-Konzept als reinen Move-Stack. Eine Audit-Runde mit Codex am 28. April 2026 hat drei kritische Stellen technisch verifiziert. Die Ergebnisse fließen als Anti-Pattern und Best-Practices in den nativen Rewrite ein.

## 2. Verifizierte Findings

### Finding 1 — `mint_empire_share_with_cosmo`: Mint ohne COSMO-Debit

**Status:** BESTÄTIGT
**Datei:** `sources/eom_nft.move`

Die Funktion `mint_empire_share_with_cosmo` prägt ein Empire Share NFT mit `paid_with_cosmo: true`, debittiert aber **keinerlei COSMO-Balance**. Es gibt keinen Aufruf von `eom_cosmo_bridge::*`, keinen Payer-Parameter, und `cosmo_mint_price` aus der `CollectionConfig` wird im Funktions-Body nicht gelesen.

Da nur `@eom` aufrufberechtigt ist, ist dies kein permissionless Exploit — aber jeder COSMO-Mint über diese Funktion wäre ökonomisch ungedeckt gewesen. Die Bridge-Kopplung war offenbar als Off-Chain-Verantwortung gedacht, ohne dass sie irgendwo im Code verankert ist.

**Native-Rewrite-Regel:** Payment und Mint müssen atomar gekoppelt sein. Der Payer wird explizit als Parameter übergeben, das Fungible Asset wird im selben Entry-Flow debittiert, und erst dann wird das NFT gemintet. Off-Chain-gekoppelte Wirtschaftsflüsse sind verboten.

### Finding 2 — `credit_cosmo`: Kein On-Chain Replay-Schutz

**Status:** BESTÄTIGT
**Datei:** `sources/eom_cosmo_bridge.move`

`credit_cosmo` nimmt `source_evm_tx: vector<u8>` als Parameter, speichert ihn aber nirgends auf der Chain. Es existiert keine `processed_txs`-Resource, kein `smart_table::contains`-Check, kein assertierter Dedup-Mechanismus. Der TX-Hash wird ausschließlich im `BridgeInEvent` emittiert — und Events sind reine Beobachtbarkeit, kein Konsensschutz.

Bei einem Doppelaufruf desselben `source_evm_tx` durch den Bridge-Admin (versehentlich oder kompromittiert) würde derselbe EVM-Lock zweimal Move-seitig gecredittet. Die `total_supply_on_move`-Variable würde stillschweigend korrumpiert, ohne Recovery-Pfad.

**Native-Rewrite-Regel:** Trusted-Admin-Attestation rechtfertigt **nicht** den Verzicht auf On-Chain Dedup. Jede Bridge-Inbound-Funktion muss processed Source-TX-IDs in einer Resource speichern und vor jedem Credit asserten. Events sind Logging, nicht Sicherheit.

### Finding 3 — `execute_proposal` vs Gov Architect: Doppelte Execution

**Status:** WIDERLEGT
**Datei:** `sources/eom_governance.move`, `sources/agents/agent_gov_architect.move`

Codex' ursprüngliche Hypothese — dass die zwei Execution-Pfade (direkt über `eom_governance::execute_proposal` und indirekt über `agent_gov_architect::execute_ready_proposal`) ein Proposal doppelt dispatchen könnten — wurde nicht bestätigt.

Der Governance-Body setzt `proposal.status = STATUS_EXECUTED` **vor** dem Dispatch zu Treasury-Withdraw oder Param-Change. Move-Transaktionen sind seriell und sehen den aktualisierten Status; ein zweiter Aufruf scheitert deterministisch an `assert!(proposal.status == STATUS_PASSED)`. Die Tatsache, dass `agent_gov_architect::execute_ready_proposal` intern wieder nur `eom_governance::execute_proposal` aufruft, macht den Architect zu einem Wrapper, nicht zu einem zweiten Dispatch-Pfad.

**Native-Rewrite-Regel (übernehmen, nicht ersetzen):** Status vor Side Effects setzen. Alle Execution-Pfade über denselben idempotenten Core-Dispatcher führen. Wrapper-Module dürfen Authority-Checks und Vorbedingungen ergänzen, aber den Dispatch nie duplizieren. Dieses Pattern hat sich bewährt und gehört in den nativen Stack.

## 3. Architektur-Anti-Pattern auf höherer Ebene

Über die drei spezifischen Findings hinaus zeigt das Repo strukturelle Schwächen, die der native Rewrite konsequent vermeidet.

**COSMO als tabellarische Bridge-Credit-Balance.** `eom_cosmo_bridge` führt COSMO-Balances in einer `SmartTable<address, u64>` und trackt `total_supply_on_move` als manuellen Counter. Das ist kein Token im Sinne des Move-Ökosystems — keine native Komposabilität, keine Standard-Tooling-Unterstützung, kein Wallet-Support, jede Buchhaltungs-Operation manuell. Im nativen Stack wird COSMO als **Fungible Asset** mit vollem FA-Standard implementiert.

**Trading als Off-Chain-Stub mit Atmos-SDK-Wartezeit.** `eom_trading` ist mit `is_live = false` deployed; alle Live-Pfade aborten mit `E_TRADING_NOT_LIVE` und tragen TODO-Kommentare *"Replace with Atmos Move SDK call when available"*. Die gesamte Trading-Architektur wartete auf eine externe DEX-Integration, die mit AutoFi nativ überflüssig wird. Im nativen Stack ist Settlement direkt auf Protokoll-Layer; es gibt keine externen Router-Abhängigkeiten mehr.

**Off-Chain gekoppelte Wirtschaftsflüsse.** Sowohl Finding 1 als auch das gesamte `credit_cosmo`/`debit_cosmo`-Modell setzen voraus, dass Off-Chain-Logik die On-Chain-Lücken schließt. Dieses Pattern ist die Wurzel sowohl der verifizierten Bugs als auch der strategischen Schwäche, die den Pivot ausgelöst hat. **Native-Rewrite-Regel:** Ökonomische Atomarität wird on-chain hergestellt oder gar nicht.

**Test-Coverage = 0.** Vierzehn Production-Module, keine einzige `#[test]`-Funktion. Keine Tests für Authority-Checks, Supply-Caps, soulbound Transfer-Locks, Governance-Lifecycle, Bridge-Accounting, Oracle-Fees. Im nativen Stack ist Test-Coverage Voraussetzung für jeden Merge — nicht "kommt später".

## 4. Was übernommen wird

Aus dem alten Stack gehen folgende Pattern in den nativen Rewrite ein:

- **Status-vor-Dispatch in Governance-Execution** (Finding 3): seriell sicher, idempotent.
- **Capability-basierte Authority** (`AgentOracleCap`, `LiquidatorCap`, `KahlessVetoCap` etc.): klar typisierte On-Chain Privilegien statt impliziter Address-Checks.
- **Resource-Account-Treasury mit getrennter Governance-Adresse**: saubere Trennung von Custody und Authority.
- **NFT-gated Access-Control über Empire Shares**: Identity-Layer bleibt erhalten, auch wenn die Execution-Schicht neu gebaut wird.

Die Lore-Schicht (Kahless, Mythyros, EOM-8-Agenten als narrative Entitäten) bleibt für Brand und Community erhalten. Die technische Manifestation als acht separate Move-Module wird durch den nativen Stack ersetzt.

## 5. Quellen

- Codex Inventur-Report: 2026-04-28, Phase 1-5 Repo-Map
- Codex Bug-Verifikation: 2026-04-28, Findings 1-3
- Supra OVC-Dokumentation: "The SupraEVM Advantage"
- Pivot-Entscheidung: 2026-04-23 (siehe COSMO-Projekt Vault)

---

*Dieses Dokument ist Teil der Archivierung. Für die aktive Architektur siehe den nativen Stack im neuen Repository.*
