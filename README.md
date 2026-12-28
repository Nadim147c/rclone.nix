# rclone.nix

> [!WARNING]
> **Experimental:** this flake and its NixOS module are experimental and may change or break without notice.

A Nix flake and NixOS module for declarative rclone mounts. It keeps mutable rclone credentials in a state file while supplying immutable remote settings and secrets as overlays.

## Usage

Add the flake to your NixOS configuration from GitHub:

```nix
inputs.rclone-nix.url = "github:Nadim147c/rclone.nix";
```

Or use FlakeHub:

```nix
inputs.rclone-nix.url = "flakehub:Nadim147c/rclone.nix/*";
```

Import the module and enable the service:

```nix
{
  imports = [ rclone-nix.nixosModules.default ];

  services.rclone-nix = {
    enable = true;
    mutableConfigPath = "/var/lib/rclone-config-proxy/rclone-mutable.conf";

    mounts.example = {
      remote = "example:";
      mountPoint = "/mnt/example";

      settings.example = {
        type = "s3";
        region = "us-east-1";
        access_key_id = "example-key";
        secret_access_keyFile = "/run/secrets/rclone-example-secret";
      };

      extraFlags = {
        vfs-cache-mode = "writes";
        transfers = 4;
      };
      autoStart = true;
    };
  };
}
```

Keys ending in `File` are resolved by the proxy. For example, `secret_access_keyFile` reads the referenced file and writes `secret_access_key` into the materialized rclone config; the secret is not stored in the mutable config or the Nix store overlay.

The module creates `rclone-<mount-name>-config` helpers for editing mutable values interactively. For a mount named `example`, run:

```sh
sudo rclone-example-config
```

## SOPS and similar tools

Secret files declared with a `File` suffix can be provided by SOPS-Nix, Agenix, disko, or other secret-management tools. Set the option to the path managed by the tool:

```nix
settings.example = {
  type = "s3";
  secret_access_keyFile = config.sops.secrets.rclone-example-secret.path;
};
```

The proxy daemon reads the secret file when materializing the mount config and replaces the `File` key with the resolved value. The resolved secret remains only in the runtime config under `/run/rclone-config-proxy`; it is not written to the mutable config or the Nix store overlay.

## Manual config editing

For each configured mount, the module provides an `rclone-<mount-name>-config` command that opens rclone's interactive config editor. Run it as root:

```sh
sudo rclone-example-config
```

The command applies the mount's overlay while editing, saves the mutable config, and removes overlaid keys from it afterward.

You can also write to `mutableConfigPath` directly, then start or restart the proxy service:

```sh
sudoedit /var/lib/rclone-config-proxy/rclone-mutable.conf
sudo systemctl restart rclone-config-proxy.service
```

## Development

Build the config proxy package:

```sh
nix build .#rclone-config-proxy
```

Run the flake checks:

```sh
nix flake check
```

Enter the development shell:

```sh
nix develop
```

## License

MIT License. See [LICENSE](LICENSE).
