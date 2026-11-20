# Store

Shared SPM package for ClickHouse + chproxy plumbing.

## Targets

- `Store` (Swift, macOS 14+, Foundation only)

## Public API

- `ClickHouseClient(config: ClickHouseConfig)` — HTTP client for
  ClickHouse. SELECT/DDL hits read URL directly; INSERT goes through the
  chproxy write URL. JSONEachRow only.
- `ChproxyManager(config: ChproxyConfig)` — spawns a chproxy binary,
  manages WAL dir + log path, runs healthcheck watchdog. Per-app instance.
- `Migrations(client:)` — idempotent DDL runner. Tracks applied versions
  in a per-database `_migrations` table. App provides ordered
  `[Migration]`.
- `StoreConfig.chproxyPort(forBundleID:)` — reads
  `chproxy_ports[<bundleID>]` from `shared/inventory.json`.

## chproxy

`ChproxyManager` supervises an external ACID insert proxy for ClickHouse.
The proxy binary is not shipped in this repository.

The `chproxy` binary itself is not part of this repository. Consumers that
need write batching build their own and pass its path to
`ChproxyManager(config:)` via `binaryPath`. Vault only uses the read path
(`ClickHouseClient`) and needs none of this.

## Inventory

`shared/inventory.json` carries a top-level `chproxy_ports`
map that reserves the 8125–8149 range:

```json
"chproxy_ports": {
  "com.stephen.exampleapp": 8125,
  
  
  
  
}
```

`StoreConfig.chproxyPort(forBundleID:)` reads this from the same
candidate paths Vault uses for inventory.json.
