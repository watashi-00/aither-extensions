-- Typed declaration of the operations this extension exposes, named by
-- the manifest "functions" field. Each entry maps an operation name to
-- its description, its params (field name to typespec), and its returns
-- typespec. A typespec is "string", "number", or "boolean", or a table:
-- { type = "table", fields = { ... }, optional = true } for a table with
-- named fields (a table without fields is open), { type = "array",
-- items = typespec }, or { type = "map", values = typespec }. Scalar
-- typespecs take the same optional flag in table form, for example
-- { type = "number", optional = true }.

return {
    render = {
        description = "Render the aggregated metrics as Prometheus text "
            .. "exposition for the host application to serve.",
        params = {
            now = { type = "number", optional = true }
        },
        returns = {
            type = "table",
            fields = {
                content_type = "string",
                body = "string",
                endpoint = "string",
                path = "string",
                enabled = "boolean",
                registered = "boolean"
            }
        }
    },
    snapshot = {
        description = "Return the aggregated metrics as structured "
            .. "series arrays instead of exposition text.",
        params = {
            now = { type = "number", optional = true }
        },
        returns = {
            type = "table",
            fields = {
                enabled = "boolean",
                registered = "boolean",
                window_seconds = "number",
                generated_at = "number",
                recorded_events = "number",
                overflow_events = "number",
                series_count = "number",
                -- Entries carry dynamic label names next to the value
                -- fields, so the entry table is declared open.
                events = {
                    type = "array",
                    items = { type = "table" }
                },
                tokens = {
                    type = "array",
                    items = { type = "table" }
                },
                cost = {
                    type = "array",
                    items = { type = "table" }
                },
                duration = {
                    type = "array",
                    items = { type = "table" }
                }
            }
        }
    },
    config = {
        description = "Return the effective configuration, including "
            .. "the endpoint the host should serve render on.",
        params = {},
        returns = {
            type = "table",
            fields = {
                enabled = "boolean",
                registered = "boolean",
                registration_error = { type = "string", optional = true },
                host = "string",
                path = "string",
                endpoint = "string",
                port = "number",
                window_seconds = "number",
                max_series = "number",
                max_label_value_bytes = "number",
                recorded_events = "number",
                overflow_events = "number",
                collectors = { type = "map", values = "boolean" },
                labels = { type = "map", values = "string" }
            }
        }
    },
    record = {
        description = "Feed one observability event manually, for hosts "
            .. "that drain runtime events themselves.",
        params = {
            event = {
                type = "table",
                fields = {
                    type = { type = "string", optional = true },
                    operation = { type = "string", optional = true },
                    outcome = { type = "string", optional = true },
                    provider = { type = "string", optional = true },
                    model = { type = "string", optional = true },
                    timestamp = { type = "number", optional = true },
                    duration_ms = { type = "number", optional = true },
                    usage = {
                        type = "table",
                        optional = true,
                        fields = {
                            prompt_tokens = {
                                type = "number", optional = true
                            },
                            completion_tokens = {
                                type = "number", optional = true
                            },
                            total_tokens = {
                                type = "number", optional = true
                            }
                        }
                    },
                    cost = {
                        type = "table",
                        optional = true,
                        fields = {
                            amount = { type = "number", optional = true },
                            currency = { type = "string", optional = true }
                        }
                    }
                }
            }
        },
        returns = {
            type = "table",
            fields = {
                recorded = "boolean",
                reason = { type = "string", optional = true }
            }
        }
    }
}
