const specs = @import("../specs.zig");
const Cmd = specs.Cmd;
const Opt = specs.Opt;

pub const cmd: Cmd = .{ .name = "vault", .desc = "Manage secrets with HashiCorp Vault", .subs = vault_subs };

const vault_http_opts: []const Opt = &.{
    .{ .names = &.{"-address"}, .desc = "Address of the Vault server (=URL)" },
    .{ .names = &.{ "-namespace", "-ns" }, .desc = "Namespace to use (=NAME)" },
    .{ .names = &.{"-header"}, .desc = "Add an HTTP header (=KEY=VALUE)" },
    .{ .names = &.{"-wrap-ttl"}, .desc = "Wrap the response, with this TTL (=TIME)" },
    .{ .names = &.{"-tls-skip-verify"}, .desc = "Skip TLS certificate checks" },
    .{ .names = &.{"-ca-cert"}, .desc = "CA certificate file (=FILE)" },
    .{ .names = &.{"-ca-path"}, .desc = "Folder of CA certificates (=DIR)" },
    .{ .names = &.{"-client-cert"}, .desc = "Client certificate file (=FILE)" },
    .{ .names = &.{"-client-key"}, .desc = "Client private key file (=FILE)" },
    .{ .names = &.{"-tls-server-name"}, .desc = "SNI host name for TLS (=NAME)" },
    .{ .names = &.{"-agent-address"}, .desc = "Address of the Agent (=URL)" },
    .{ .names = &.{"-mfa"}, .desc = "MFA credentials to send (=VALUE)" },
    .{ .names = &.{"-non-interactive"}, .desc = "Never ask for input" },
    .{ .names = &.{"-output-curl-string"}, .desc = "Print the curl command, do not run" },
    .{ .names = &.{"-output-policy"}, .desc = "Print the policy this needs, do not run" },
    .{ .names = &.{"-policy-override"}, .desc = "Override a soft-mandatory Sentinel policy" },
    .{ .names = &.{"-disable-redirects"}, .desc = "Do not follow a redirect" },
};

const vault_field_opts: []const Opt = &.{
    .{ .names = &.{"-field"}, .desc = "Print only this field (=NAME)" },
    .{ .names = &.{"-format"}, .desc = "table, json, yaml or pretty (=NAME)" },
};

const vault_read_only_opts: []const Opt = &.{
    .{ .names = &.{"-field"}, .desc = "Print only this field (=NAME)" },
    .{ .names = &.{"-format"}, .desc = "table, json, yaml, pretty or raw (=NAME)" },
    .{ .names = &.{"-snapshot-id"}, .desc = "Read from this loaded snapshot (=ID)" },
};

const vault_write_only_opts: []const Opt = &.{
    .{ .names = &.{ "-force", "-f" }, .desc = "Allow a write with no key=value pairs" },
};

const vault_list_only_opts: []const Opt = &.{
    .{ .names = &.{"-format"}, .desc = "table, json, yaml or pretty (=NAME)" },
    .{ .names = &.{"-detailed"}, .desc = "Show more metadata" },
    .{ .names = &.{"-snapshot-id"}, .desc = "Read from this loaded snapshot (=ID)" },
};

const vault_status_only_opts: []const Opt = &.{
    .{ .names = &.{"-format"}, .desc = "table, json, yaml or pretty (=NAME)" },
};

const vault_login_only_opts: []const Opt = &.{
    .{ .names = &.{"-method"}, .desc = "Auth method, like userpass or ldap (=TYPE)" },
    .{ .names = &.{"-path"}, .desc = "Path where the auth method is enabled (=PATH)" },
    .{ .names = &.{"-no-store"}, .desc = "Do not save the token" },
    .{ .names = &.{"-no-print"}, .desc = "Do not show the token" },
    .{ .names = &.{"-token-only"}, .desc = "Print only the token, do not save it" },
};

const vault_kv_get_only_opts: []const Opt = &.{
    .{ .names = &.{"-mount"}, .desc = "Path where the KV engine is mounted (=PATH)" },
    .{ .names = &.{"-version"}, .desc = "Version to read (=N)" },
};

const vault_kv_put_only_opts: []const Opt = &.{
    .{ .names = &.{"-mount"}, .desc = "Path where the KV engine is mounted (=PATH)" },
    .{ .names = &.{"-cas"}, .desc = "Check-And-Set: write only at this version (=N)" },
};

const vault_read_opts: []const Opt = vault_read_only_opts ++ vault_http_opts;
const vault_write_opts: []const Opt = vault_write_only_opts ++ vault_field_opts ++ vault_http_opts;
const vault_delete_opts: []const Opt = vault_field_opts ++ vault_http_opts;
const vault_list_opts: []const Opt = vault_list_only_opts ++ vault_http_opts;
const vault_status_opts: []const Opt = vault_status_only_opts ++ vault_http_opts;
const vault_login_opts: []const Opt = vault_login_only_opts ++ vault_field_opts ++ vault_http_opts;
const vault_kv_get_opts: []const Opt = vault_kv_get_only_opts ++ vault_field_opts ++ vault_http_opts;
const vault_kv_put_opts: []const Opt = vault_kv_put_only_opts ++ vault_field_opts ++ vault_http_opts;

const vault_subs: []const Cmd = &.{
    .{ .name = "read", .desc = "Read data and secrets", .opts = vault_read_opts },
    .{ .name = "write", .desc = "Write data, config and secrets", .opts = vault_write_opts },
    .{ .name = "kv", .desc = "Work with the Key-Value storage", .subs = &.{
        .{ .name = "get", .desc = "Read data from the KV store", .opts = vault_kv_get_opts },
        .{ .name = "put", .desc = "Set or update data in the KV store", .opts = vault_kv_put_opts },
        .{ .name = "list", .desc = "List data or secrets" },
        .{ .name = "delete", .desc = "Delete versions in the KV store" },
        .{ .name = "patch", .desc = "Update data without overwriting the rest" },
        .{ .name = "metadata", .desc = "Work with the metadata of a key" },
        .{ .name = "undelete", .desc = "Bring back deleted versions" },
        .{ .name = "rollback", .desc = "Go back to an older version of the data" },
        .{ .name = "destroy", .desc = "Remove versions for good" },
        .{ .name = "enable-versioning", .desc = "Turn on versioning for a KV store" },
    } },
    .{ .name = "login", .desc = "Log in on this machine", .opts = vault_login_opts },
    .{ .name = "list", .desc = "List data or secrets", .opts = vault_list_opts },
    .{ .name = "delete", .desc = "Delete secrets and config", .opts = vault_delete_opts },
    .{ .name = "status", .desc = "Print the seal and HA status", .opts = vault_status_opts },
    .{ .name = "token", .desc = "Work with tokens", .subs = &.{
        .{ .name = "lookup", .desc = "Show information about a token" },
        .{ .name = "create", .desc = "Create a new token" },
        .{ .name = "renew", .desc = "Renew a token lease" },
        .{ .name = "revoke", .desc = "Revoke a token and its children" },
        .{ .name = "capabilities", .desc = "Print what a token can do on a path" },
    } },
    .{ .name = "secrets", .desc = "Work with secrets engines", .subs = &.{
        .{ .name = "list", .desc = "List enabled secrets engines" },
        .{ .name = "enable", .desc = "Enable a secrets engine" },
        .{ .name = "disable", .desc = "Disable a secrets engine" },
        .{ .name = "move", .desc = "Move a secrets engine to a new path" },
        .{ .name = "tune", .desc = "Change the config of a secrets engine" },
    } },
    .{ .name = "auth", .desc = "Work with auth methods", .subs = &.{
        .{ .name = "list", .desc = "List enabled auth methods" },
        .{ .name = "enable", .desc = "Enable a new auth method" },
        .{ .name = "disable", .desc = "Disable an auth method" },
        .{ .name = "help", .desc = "Print the usage of an auth method" },
        .{ .name = "move", .desc = "Move an auth method to a new path" },
        .{ .name = "tune", .desc = "Change the config of an auth method" },
    } },
    .{ .name = "policy", .desc = "Work with policies", .subs = &.{
        .{ .name = "list", .desc = "List the installed policies" },
        .{ .name = "read", .desc = "Print a policy" },
        .{ .name = "write", .desc = "Upload a named policy from a file" },
        .{ .name = "delete", .desc = "Delete a policy by name" },
        .{ .name = "fmt", .desc = "Format a policy file on disk" },
    } },
    .{ .name = "operator", .desc = "Do operator tasks", .subs = &.{
        .{ .name = "unseal", .desc = "Unseal the Vault server" },
        .{ .name = "seal", .desc = "Seal the Vault server" },
        .{ .name = "init", .desc = "Initialize a server" },
        .{ .name = "raft", .desc = "Work with the raft storage backend" },
        .{ .name = "members", .desc = "List the nodes in the cluster" },
        .{ .name = "key-status", .desc = "Show information about the active encryption key" },
        .{ .name = "step-down", .desc = "Force Vault to give up active duty" },
        .{ .name = "generate-root", .desc = "Make a new root, DR or recovery token" },
        .{ .name = "rekey", .desc = "Make new unseal keys" },
        .{ .name = "rotate", .desc = "Rotate the encryption key" },
        .{ .name = "migrate", .desc = "Move Vault data between storage backends" },
        .{ .name = "diagnose", .desc = "Find problems with starting Vault" },
        .{ .name = "usage", .desc = "List past client counts" },
        .{ .name = "utilization", .desc = "Make a license utilization report bundle" },
    } },
    .{ .name = "lease", .desc = "Work with leases", .subs = &.{
        .{ .name = "lookup", .desc = "Look up the lease of a secret" },
        .{ .name = "renew", .desc = "Renew the lease of a secret" },
        .{ .name = "revoke", .desc = "Revoke leases and secrets" },
    } },
    .{ .name = "unwrap", .desc = "Unwrap a wrapped secret" },
    .{ .name = "patch", .desc = "Patch data, config and secrets" },
    .{ .name = "server", .desc = "Start a Vault server" },
    .{ .name = "agent", .desc = "Start a Vault agent" },
    .{ .name = "proxy", .desc = "Start a Vault Proxy" },
    .{ .name = "audit", .desc = "Work with audit devices" },
    .{ .name = "namespace", .desc = "Work with namespaces" },
    .{ .name = "plugin", .desc = "Work with plugins and the catalog" },
    .{ .name = "pki", .desc = "Work with the PKI secrets engine" },
    .{ .name = "transit", .desc = "Work with the Transit secrets engine" },
    .{ .name = "transform", .desc = "Work with the Transform secrets engine" },
    .{ .name = "ssh", .desc = "Start an SSH session" },
    .{ .name = "path-help", .desc = "Get API help for paths" },
    .{ .name = "monitor", .desc = "Stream log messages from a Vault server" },
    .{ .name = "debug", .desc = "Run the debug command" },
    .{ .name = "print", .desc = "Print runtime configurations" },
    .{ .name = "events", .desc = "Subscribe to events", .subs = &.{
        .{ .name = "subscribe", .desc = "Subscribe to events" },
    } },
    .{ .name = "hcp", .desc = "Connect to an HCP Vault cluster", .subs = &.{
        .{ .name = "connect", .desc = "Connect to an HCP Vault cluster" },
        .{ .name = "disconnect", .desc = "Disconnect from the HCP Vault cluster" },
    } },
    .{ .name = "tpm", .desc = "Work with TPM authentication" },
    .{ .name = "version-history", .desc = "Print the version history of the server" },
};
