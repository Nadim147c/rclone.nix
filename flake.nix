{
  inputs = {
    nixpkgs.url = "https://channels.nixos.org/nixos-26.11/nixexprs.tar.xz";
  };

  outputs =
    { self, nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      perSystem = f: nixpkgs.lib.genAttrs systems (system: f (import nixpkgs { inherit system; }));
    in
    {
      nixosModules.default = import ./module.nix;

      packages = perSystem (pkgs: rec {
        default = pkgs.callPackage ./proxy.nix { };
        rclone-config-proxy = default;
      });

      devShells = perSystem (pkgs: {
        default = pkgs.mkShell {
          name = "material";
          buildInputs = with pkgs; [
            go
          ];
        };
      });

      checks = perSystem (pkgs: {
        rclone-nix = pkgs.testers.runNixOSTest {
          name = "rclone-nix-test";

          nodes.machine = { ... }: {
            imports = [ self.nixosModules.default ];

            services.rclone-nix = {
              enable = true;
              mutableConfigPath = "/var/lib/rclone-config-proxy/rclone-mutable.conf";
              mounts.testremote = {
                remote = "testremote:";
                mountPoint = "/mnt/testremote";
                autoStart = false;
                settings = {
                  testremote = {
                    type = "alias";
                    remote = "/tmp/rclone-backing";
                  };
                };
              };
            };
          };

          testScript = ''
            machine.wait_for_unit("rclone-config-proxy.service")
            machine.wait_for_file("/run/rclone-config-proxy/proxy.sock")

            # The config helper must not silently grant the rclone service
            # account's credentials to an unprivileged caller.
            machine.fail("su -s /bin/sh nobody -c 'rclone-testremote-config --help'")
            machine.succeed("rclone-testremote-config --help")

            # The daemon must reject other users even if file permissions don't.
            # socat talks to the socket directly, bypassing the client's check.
            sock = "/run/rclone-config-proxy/proxy.sock"
            machine.succeed(f"chmod o+x /run/rclone-config-proxy && chmod 666 {sock}")
            reply = machine.succeed(
                f"su -s /bin/sh nobody -c '${pkgs.socat}/bin/socat - UNIX-CONNECT:{sock} </dev/null'"
            )
            assert "permission denied" in reply, reply
            machine.succeed(f"chmod o-x /run/rclone-config-proxy && chmod 600 {sock}")

            # The client must refuse to talk to another user's daemon.
            machine.succeed(
                "systemd-run --unit=fake-proxy --uid=nobody "
                "${pkgs.socat}/bin/socat UNIX-LISTEN:/tmp/fake.sock,fork,mode=0666 /dev/null"
            )
            machine.wait_for_file("/tmp/fake.sock")
            for user in ["root", "rclone"]:
                out = machine.fail(
                    f"su -s /bin/sh {user} -c 'rclone-config-proxy --sock /tmp/fake.sock sync' 2>&1"
                )
                assert "untrusted daemon" in out, out
            machine.succeed("systemctl stop fake-proxy.service")

            machine.succeed("""
              install -d -o rclone -g rclone /tmp/rclone-backing
              cat <<'EOF' > /var/lib/rclone-config-proxy/rclone-mutable.conf
            [testremote]
            token = {"access_token":"seed-token"}
            EOF
              chown rclone:rclone /var/lib/rclone-config-proxy/rclone-mutable.conf

              cat <<'EOF' > /tmp/overlay.json
            {"testremote":{"type":"alias","remote":"/tmp/rclone-backing"}}
            EOF
              chown rclone:rclone /tmp/overlay.json
            """)

            status, out = machine.execute("""
              su -s /bin/sh rclone -c '
                RCLONE_PROXY_SOCK=/run/rclone-config-proxy/proxy.sock \
                RCLONE_PROXY_RUNTIME_DIR=/run/rclone-config-proxy \
                  rclone-config-proxy create testremote /tmp/overlay.json
              ' 2>&1
            """)
            if status != 0:
                diag = machine.execute("ls -la /run/rclone-config-proxy; journalctl -u rclone-config-proxy.service --no-pager -n 50")[1]
                raise AssertionError(f"create failed (exit {status}):\n{out}\n\nDiagnostics:\n{diag}")

            conf_path = out.strip()
            assert conf_path == "/run/rclone-config-proxy/testremote.conf", f"unexpected path: {conf_path}"

            materialized = machine.succeed(f"cat {conf_path}")
            assert "seed-token" in materialized
            assert "type = alias" in materialized
            assert "remote = /tmp/rclone-backing" in materialized

            machine.succeed(f"rclone --config {conf_path} listremotes | grep -q '^testremote:$'")

            machine.systemctl("stop rclone-config-proxy.service")
            mutable_after = machine.succeed("cat /var/lib/rclone-config-proxy/rclone-mutable.conf")
            assert "seed-token" in mutable_after
            assert "type = alias" not in mutable_after

            machine.systemctl("start rclone-config-proxy.service")
            machine.wait_for_file("/run/rclone-config-proxy/proxy.sock")
            machine.succeed("""
              su -s /bin/sh rclone -c '
                RCLONE_PROXY_SOCK=/run/rclone-config-proxy/proxy.sock \
                RCLONE_PROXY_RUNTIME_DIR=/run/rclone-config-proxy \
                  rclone-config-proxy remove testremote
              '
            """)
            machine.fail(f"test -e {conf_path}")
          '';
        };

        rclone-nix-secrets = pkgs.testers.runNixOSTest {
          name = "rclone-nix-secrets-test";

          nodes.machine = { ... }: {
            imports = [ self.nixosModules.default ];

            services.rclone-nix = {
              enable = true;
              mounts.testremote = {
                remote = "testremote:";
                mountPoint = "/mnt/testremote";
                autoStart = false;
                settings.testremote = {
                  type = "alias";
                  remote = "/tmp";
                  test_secretFile = "/var/lib/rclone-config-proxy/secret";
                };
              };
            };
          };

          testScript = ''
            def proxy(args: str) -> str:
                sock = "/run/rclone-config-proxy/proxy.sock"
                return f"su -s /bin/sh rclone -c 'RCLONE_PROXY_SOCK={sock} rclone-config-proxy {args}'"

            secret_path = "/var/lib/rclone-config-proxy/secret"
            mutable = "/var/lib/rclone-config-proxy/rclone-mutable.conf"
            conf = "/run/rclone-config-proxy/testremote.conf"

            machine.wait_for_unit("rclone-config-proxy.service")
            machine.wait_for_file("/run/rclone-config-proxy/proxy.sock")

            # Use the overlay JSON that the module generated for the mount unit.
            unit = "/etc/systemd/system/rclone-mount-testremote.service"
            script = machine.succeed(f"sed -n 's/^ExecStart=//p' {unit}").strip()
            overlay = machine.succeed(
                f"grep -o '/nix/store/[^ )]*-rclone-overlay-testremote[.]json' {script}"
            ).strip()

            # A missing secret file must fail and leave no config behind.
            out = machine.fail(proxy(f"create testremote {overlay}") + " 2>&1")
            assert "read secret file" in out, out
            machine.fail(f"test -e {conf}")

            # Trailing whitespace and newlines must be trimmed.
            machine.succeed(f"install -m 0400 -o rclone -g rclone /dev/null {secret_path}")
            machine.succeed(f"printf 's3cr3t-value  \\n\\n' > {secret_path}")
            machine.succeed(proxy(f"create testremote {overlay}"))

            lines = machine.succeed(f"cat {conf}").splitlines()
            assert "test_secret = s3cr3t-value" in lines, lines
            assert not any(line.startswith("test_secretFile") for line in lines), lines

            # The secret must not be in the world-readable store.
            machine.fail(f"grep -q s3cr3t-value {overlay}")

            # sync must strip the secret but keep other state.
            machine.succeed(
                f"printf '[testremote]\\ntoken = seed-token\\ntest_secret = s3cr3t-value\\n' > {mutable}"
            )
            machine.succeed(f"chown rclone:rclone {mutable}")
            machine.succeed(proxy("sync"))
            after = machine.succeed(f"cat {mutable}")
            assert "seed-token" in after, after
            assert "test_secret" not in after, after
            assert "s3cr3t-value" not in after, after
          '';
        };
      });
    };
}
