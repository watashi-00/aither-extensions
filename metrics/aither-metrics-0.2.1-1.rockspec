package = "aither-metrics"
version = "0.2.1-1"
source = {
    url = "git+https://github.com/watashi-00/aither-extensions.git",
    tag = "metrics-v0.2.1",
    dir = "aither-extensions/metrics"
}
description = {
    summary = "Prometheus metrics extension for the Aither Runtime",
    detailed = "Aggregates Aither Runtime observability events into bounded "
        .. "counters and renders Prometheus text exposition for the host "
        .. "application to serve.",
    homepage = "https://github.com/watashi-00/aither-extensions/tree/main/metrics",
    license = "Apache-2.0"
}
dependencies = {
    "lua >= 5.1"
}
build = {
    type = "builtin",
    modules = {
        ["aither.extensions.metrics"] = "init.lua",
        ["aither.extensions.metrics.manifest"] = "manifest.lua",
        ["aither.extensions.metrics.functions"] = "functions.lua",
        ["aither_metrics.config"] = "aither_metrics/config.lua"
    }
}
