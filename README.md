# aither-extensions

Official extensions for the [Aither](https://github.com/watashi-00/Aither)
Runtime. Each top-level directory is one extension: a `manifest.lua`
declaring its name, its own version, the Aither version it targets, and its
extension compatibility level, plus its Lua entrypoint.

| Extension | Package | Version | Aither | Compatibility |
| --- | --- | --- | --- | --- |
| [metrics](metrics/README.md) | `dev.aither.metrics` | 0.1.0 | 0.7.0 | 1 |

Extensions are trusted Lua code running in the Runtime Lua state. They are
not sandboxed; only load extensions you trust.

## Distribution index

`index.json` at the repository root is the distribution contract. Each entry
names an extension and lists every file in its directory with a SHA-256:

```json
{
  "entries": [
    {
      "name": "metrics",
      "package": "dev.aither.metrics",
      "version": "0.1.0",
      "aither_version": "0.7.0",
      "compatibility": 1,
      "path": "metrics",
      "files": [
        { "path": "metrics/manifest.lua", "sha256": "..." }
      ]
    }
  ]
}
```

A client downloads each file from
`https://raw.githubusercontent.com/watashi-00/aither-extensions/main/<path>`,
verifies its SHA-256 against the index, and only then loads the extension.
The index is generated, never edited by hand:

```sh
python3 scripts/generate_index.py          # regenerate index.json
python3 scripts/generate_index.py --check  # fail if index.json is stale
```

CI runs the check on every push, validates each manifest, and runs the Lua
tests of every extension.

## Adding an extension

1. Create a directory with `manifest.lua`, `init.lua`, a LuaRocks rockspec,
   a README, and tests under `tests/`.
2. Run `python3 scripts/generate_index.py` and commit the updated
   `index.json` with the extension.
3. Keep the manifest versions honest: `version` is the extension version,
   `aither_version` is the Aither release it was built and tested against,
   and `compatibility` is the extension compatibility level that gates
   loading.

## License

Apache-2.0, same as Aither. See [LICENSE](LICENSE).
