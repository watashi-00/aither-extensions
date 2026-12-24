# aither-extensions

Official extensions for the [Aither](https://github.com/watashi-00/Aither)
Runtime. Each top-level directory is one extension: a `manifest.lua`
declaring its name, its own version, the Aither version it targets, and its
extension compatibility level, plus its Lua entrypoint. `manifest.lua` is
the single source of truth for that identity. There is no committed
distribution index.

The directory name is the extension short name, used to address it in tags
and release assets. The manifest `name` is the package identity the Runtime
loads, and its last segment must equal the directory name.

| Extension | Package | Version | Aither | Compatibility |
| --- | --- | --- | --- | --- |
| [metrics](metrics/README.md) | `dev.aither.metrics` | 0.2.2 | 0.7.0 | 1 |

Extensions are trusted Lua code running in the Runtime Lua state. They are
not sandboxed; only load extensions you trust.

An extension may declare its operations in a `functions.lua` beside the
manifest, named by the manifest `functions` field. The declaration types,
the boundary validation rules, and the Java, JavaScript and TypeScript
conversion of each declared type are documented in the Aither extension
guide: https://github.com/watashi-00/Aither/blob/main/docs/extensions.md

## Official distribution

Official extensions are distributed by short name through GitHub Releases,
one extension per release. A release is tagged `<name>-v<version>`, where
`<version>` equals the version in `<name>/manifest.lua`, and carries two
assets:

- `<name>-<version>.tar.gz`, the extension directory with `manifest.lua`
  at the archive root;
- `<name>-<version>.tar.gz.sha256`, its SHA-256 checksum.

A client resolves an official extension by short name to that release,
downloads the archive, verifies the SHA-256, and only then extracts and
loads it. Manually, for `metrics` 0.2.2:

```sh
gh release download metrics-v0.2.2 \
    --repo watashi-00/aither-extensions \
    --pattern 'metrics-0.2.2.tar.gz*'
sha256sum -c metrics-0.2.2.tar.gz.sha256
mkdir -p extensions/metrics
tar -xzf metrics-0.2.2.tar.gz -C extensions/metrics
```

The same assets are reachable without `gh` at
`https://github.com/watashi-00/aither-extensions/releases/download/metrics-v0.2.2/metrics-0.2.2.tar.gz`
and the matching `.sha256` URL.

## Development fallback

Code that has no release yet is pinned by full commit SHA, never by branch
name, so what was fetched cannot move afterwards:

```sh
git clone https://github.com/watashi-00/aither-extensions.git
git -C aither-extensions checkout <full-commit-sha>
```

or as a source archive from
`https://github.com/watashi-00/aither-extensions/archive/<full-commit-sha>.tar.gz`.
There is no checksum asset on this path; the commit SHA is the integrity
anchor, and the `manifest.lua` inside the tree states the version actually
fetched. Prefer a release asset whenever one exists.

## LuaRocks

The official metrics extension is published on
[luarocks.org](https://luarocks.org/modules/watashi-00/aither-metrics) as
`aither-metrics`. It only works when loaded as an extension inside the
Aither Runtime; it is not a standalone Lua library and does not serve
metrics by itself.

Installing into the Lua 5.5 tree Aither scans requires LuaRocks 3.13 or
newer, the first release with Lua 5.5 support. Older distribution
packages may not be able to build a Lua 5.5 tree.

```sh
luarocks --lua-version 5.5 --tree .luarocks install aither-metrics 0.2.2-1
```

Then pass `.luarocks` as a LuaRocks source to the Runtime and enable
`dev.aither.metrics`. Java users generate the typed interface during the
build with the Aither Maven plugin; JavaScript users load the extension and
call `runtime.extensionInterface` or generate types from
`readExtensionDeclaration`. The GitHub Release archive and its SHA-256
above remain the checksum-verified official distribution.

## Adding an extension

1. Create a directory with `manifest.lua`, `init.lua`, a LuaRocks rockspec,
   a README, and tests under `tests/`. The last segment of the manifest
   `name` must equal the directory name.
2. Keep the manifest versions honest: `version` is the extension version,
   `aither_version` is the Aither release it was built and tested against,
   and `compatibility` is the extension compatibility level that gates
   loading. Nothing else records these values; there is no index to
   regenerate or commit.
3. CI validates every manifest (name, folder, version) and runs the Lua
   tests of every extension.
4. To release, tag `<name>-v<version>` with the version from the manifest.
   The release workflow validates the manifest against the tag, runs the
   extension tests, packages `<name>-<version>.tar.gz` with `manifest.lua`
   at the root plus its `.sha256`, and publishes the GitHub Release.

## License

Apache-2.0, same as Aither. See [LICENSE](LICENSE).
