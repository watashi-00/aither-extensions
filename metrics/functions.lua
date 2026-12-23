-- Typed declaration of the operations this extension exposes, named by
-- the manifest "functions" field. Each entry maps an operation name to
-- its description, its params (field name to typespec), and its returns
-- typespec. A typespec is "string", "integer", "float", "number", or
-- "boolean", or a table: integer and float are explicit, number accepts
-- both, and numeric types may declare min and max bounds. Table form:
-- { type = "table", fields = { ... }, optional = true } for a table with
-- named fields (a table without fields is open), { type = "array",
-- items = typespec }, or { type = "map", values = typespec }. Scalar
-- typespecs take the same optional flag in table form, for example
-- { type = "float", optional = true }.

return {
    render = {
        description = "Render the aggregated metrics as Prometheus text "
            .. "exposition for the host application to serve.",
        params = {
            now = { type = "float", optional = true }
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
            now = { type = "float", optional = true }
        },
        returns = {
            type = "table",
            fields = {
                enabled = "boolean",
                registered = "boolean",
                window_seconds = "float",
                generated_at = "float",
                recorded_events = "integer",
                overflow_events = "integer",
                series_count = "integer",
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
                port = { type = "integer", min = 1, max = 65535 },
                window_seconds = "float",
                max_series = "integer",
                max_label_value_bytes = "integer",
                recorded_events = "integer",
                overflow_events = "integer",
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
                    timestamp = { type = "float", optional = true },
                    duration_ms = { type = "float", optional = true },
                    usage = {
                        type = "table",
                        optional = true,
                        fields = {
                            prompt_tokens = {
                                type = "integer", optional = true
                            },
                            completion_tokens = {
                                type = "integer", optional = true
                            },
                            total_tokens = {
                                type = "integer", optional = true
                            }
                        }
                    },
                    cost = {
                        type = "table",
                        optional = true,
                        fields = {
                            amount = { type = "float", optional = true },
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
