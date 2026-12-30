package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"os/signal"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"unicode"

	"github.com/spf13/cobra"
	"github.com/unknwon/goconfig"
)

type Overlay map[string]map[string]string

type rpcRequest struct {
	Op      string  `json:"op"` // "create", "sync", "remove"
	Name    string  `json:"name,omitempty"`
	Overlay Overlay `json:"overlay,omitempty"`
}

type rpcResponse struct {
	OK    bool   `json:"ok"`
	Path  string `json:"path,omitempty"`
	Error string `json:"error,omitempty"`
}

type proxyServer struct {
	mu          sync.Mutex
	mutablePath string
	runtimeDir  string
	overlays    map[string]Overlay
}

func setOverlay(o Overlay, section, key, value string) {
	if o[section] == nil {
		o[section] = map[string]string{}
	}
	o[section][key] = value
}

func readOverlay(o Overlay) (Overlay, error) {
	resolved := Overlay{}
	for section, obj := range o {
		for key, value := range obj {
			targetKey, isFile := strings.CutSuffix(key, "File")
			if !isFile || targetKey == "" {
				setOverlay(resolved, section, key, value)
				continue
			}
			content, err := os.ReadFile(value)
			if err != nil {
				return nil, fmt.Errorf("read secret file %s for %s.%s: %w", value, section, targetKey, err)
			}
			secret := strings.TrimRightFunc(string(content), unicode.IsSpace)
			setOverlay(resolved, section, targetKey, secret)
		}
	}
	return resolved, nil
}

func main() {
	var (
		sockPath    string
		mutablePath string
		runtimeDir  string
		serverUser  string
	)

	rootCmd := &cobra.Command{
		Use:           "rclone-config-proxy",
		Short:         "Proxy daemon and CLI for overlaying immutable/secret rclone config values",
		SilenceUsage:  true,
		SilenceErrors: true,
	}

	rootCmd.PersistentFlags().StringVar(&sockPath, "sock", envOr("RCLONE_PROXY_SOCK", defaultSockPath()), "Path to proxy Unix socket")
	rootCmd.PersistentFlags().StringVar(&mutablePath, "mutable", envOr("RCLONE_PROXY_MUTABLE", defaultMutablePath()), "Path to mutable rclone config")
	rootCmd.PersistentFlags().StringVar(&runtimeDir, "runtime-dir", envOr("RCLONE_PROXY_RUNTIME_DIR", defaultRuntimeDir()), "Runtime directory for materialized configs")
	rootCmd.PersistentFlags().StringVar(&serverUser, "server-user", envOr("RCLONE_PROXY_SERVER_USER", "rclone"), "Daemon account that a root client also trusts")

	serveCmd := &cobra.Command{
		Use:   "serve",
		Short: "Run the proxy daemon",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			srv := &proxyServer{
				mutablePath: mutablePath,
				runtimeDir:  runtimeDir,
				overlays:    make(map[string]Overlay),
			}
			return srv.run(sockPath)
		},
	}

	createCmd := &cobra.Command{
		Use:   "create <name> <immutable.json>",
		Short: "Materialize a config with overlay and *File secrets resolved",
		Args:  cobra.ExactArgs(2),
		RunE: func(cmd *cobra.Command, args []string) error {
			raw, err := os.ReadFile(args[1])
			if err != nil {
				return fmt.Errorf("read overlay: %w", err)
			}
			var rawOverlay Overlay
			if err := json.Unmarshal(raw, &rawOverlay); err != nil {
				return fmt.Errorf("parse overlay: %w", err)
			}
			resolvedOverlay, err := readOverlay(rawOverlay)
			if err != nil {
				return err
			}
			resp, err := callDaemon(sockPath, serverUser, rpcRequest{
				Op:      "create",
				Name:    args[0],
				Overlay: resolvedOverlay,
			})
			if err != nil {
				return fmt.Errorf("create: %w", err)
			}
			fmt.Fprintln(cmd.OutOrStdout(), resp.Path)
			return nil
		},
	}

	syncCmd := &cobra.Command{
		Use:   "sync",
		Short: "Strip overlaid/secret keys from the mutable config file",
		Args:  cobra.NoArgs,
		RunE: func(cmd *cobra.Command, args []string) error {
			if _, err := callDaemon(sockPath, serverUser, rpcRequest{Op: "sync"}); err != nil {
				return fmt.Errorf("sync: %w", err)
			}
			return nil
		},
	}

	removeCmd := &cobra.Command{
		Use:   "remove <name>",
		Short: "Remove a materialized config and its tracked overlay",
		Args:  cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			if _, err := callDaemon(sockPath, serverUser, rpcRequest{Op: "remove", Name: args[0]}); err != nil {
				return fmt.Errorf("remove: %w", err)
			}
			return nil
		},
	}

	rootCmd.AddCommand(serveCmd, createCmd, syncCmd, removeCmd)

	if err := rootCmd.Execute(); err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		os.Exit(1)
	}
}

func (s *proxyServer) run(sockPath string) error {
	if err := os.MkdirAll(filepath.Dir(sockPath), 0o700); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.mutablePath), 0o700); err != nil {
		return err
	}
	if err := os.MkdirAll(s.runtimeDir, 0o700); err != nil {
		return err
	}
	_ = os.Remove(sockPath)

	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		return err
	}
	defer ln.Close()
	defer os.Remove(sockPath)
	_ = os.Chmod(sockPath, 0o600)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		_ = ln.Close()
	}()

	for {
		conn, err := ln.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return nil
			}
			return err
		}
		go s.handleConn(conn)
	}
}

func (s *proxyServer) handleConn(conn net.Conn) {
	defer conn.Close()

	// Defense in depth on top of the 0600 socket mode, which is only applied
	// after Listen has already created the socket.
	uid, err := peerUID(conn)
	if err != nil {
		writeResp(conn, rpcResponse{Error: "verify peer credentials: " + err.Error()})
		return
	}
	if !allowedUID(uid, os.Geteuid()) {
		writeResp(conn, rpcResponse{Error: "permission denied"})
		return
	}

	var req rpcRequest
	if err := json.NewDecoder(conn).Decode(&req); err != nil {
		writeResp(conn, rpcResponse{Error: err.Error()})
		return
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	switch req.Op {
	case "create":
		outPath, err := s.createConfig(req.Name, req.Overlay)
		if err != nil {
			writeResp(conn, rpcResponse{Error: err.Error()})
			return
		}
		writeResp(conn, rpcResponse{OK: true, Path: outPath})

	case "sync":
		if err := s.syncMutableFromOverlays(); err != nil {
			writeResp(conn, rpcResponse{Error: err.Error()})
			return
		}
		writeResp(conn, rpcResponse{OK: true})

	case "remove":
		if err := validateConfigName(req.Name); err != nil {
			writeResp(conn, rpcResponse{Error: err.Error()})
			return
		}
		delete(s.overlays, req.Name)
		_ = os.Remove(s.materializedPath(req.Name))
		writeResp(conn, rpcResponse{OK: true})

	default:
		writeResp(conn, rpcResponse{Error: "unknown op: " + req.Op})
	}
}

func (s *proxyServer) createConfig(name string, immutable Overlay) (string, error) {
	if err := validateConfigName(name); err != nil {
		return "", err
	}

	cfg, err := loadMutableConfig(s.mutablePath)
	if err != nil {
		return "", err
	}

	// Merge immutable overlay onto the loaded mutable config.
	for section, keys := range immutable {
		for key, value := range keys {
			cfg.SetValue(section, key, value)
		}
	}

	var buf bytes.Buffer
	if err := goconfig.SaveConfigData(cfg, &buf); err != nil {
		return "", err
	}

	outPath := s.materializedPath(name)
	if err := writeAtomic(outPath, buf.Bytes(), 0o600); err != nil {
		return "", err
	}

	s.overlays[name] = immutable
	return outPath, nil
}

// syncMutableFromOverlays strips immutable keys from the latest mutable config
// (preserving OAuth tokens/state rclone wrote) and saves it back.
func (s *proxyServer) syncMutableFromOverlays() error {
	cfg, err := loadMutableConfig(s.mutablePath)
	if err != nil {
		return err
	}

	for _, immutable := range s.overlays {
		for section, keys := range immutable {
			for key := range keys {
				cfg.DeleteKey(section, key)
			}
		}
	}

	var buf bytes.Buffer
	if err := goconfig.SaveConfigData(cfg, &buf); err != nil {
		return err
	}
	return writeAtomic(s.mutablePath, buf.Bytes(), 0o600)
}

func (s *proxyServer) materializedPath(name string) string {
	return filepath.Join(s.runtimeDir, name+".conf")
}

func loadMutableConfig(path string) (*goconfig.ConfigFile, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return goconfig.LoadFromReader(bytes.NewReader(nil))
		}
		return nil, err
	}
	return goconfig.LoadFromReader(bytes.NewReader(data))
}

func writeAtomic(target string, data []byte, perm os.FileMode) error {
	tmp := target + ".tmp"
	if err := os.WriteFile(tmp, data, perm); err != nil {
		return err
	}
	return os.Rename(tmp, target)
}

func callDaemon(sockPath, serverUser string, req rpcRequest) (rpcResponse, error) {
	conn, err := net.Dial("unix", sockPath)
	if err != nil {
		return rpcResponse{}, err
	}
	defer conn.Close()

	// The request can carry secrets, so check who is listening before sending.
	uid, err := peerUID(conn)
	if err != nil {
		return rpcResponse{}, fmt.Errorf("verify daemon credentials: %w", err)
	}
	self := os.Geteuid()
	if !allowedUID(uid, self) && !(self == 0 && uid == lookupUID(serverUser)) {
		return rpcResponse{}, fmt.Errorf("untrusted daemon on %s (uid %d)", sockPath, uid)
	}

	// The daemon may reply and close before reading the request, so try to
	// read a response even if the write failed.
	writeErr := json.NewEncoder(conn).Encode(req)
	var resp rpcResponse
	if err := json.NewDecoder(conn).Decode(&resp); err != nil {
		return rpcResponse{}, errors.Join(writeErr, err)
	}
	if !resp.OK {
		return resp, errors.New(resp.Error)
	}
	return resp, nil
}

func writeResp(conn net.Conn, resp rpcResponse) {
	_ = json.NewEncoder(conn).Encode(resp)
}

func validateConfigName(name string) error {
	if name == "" || strings.ContainsAny(name, `/\`) {
		return errors.New("invalid config name")
	}
	return nil
}

// allowedUID reports whether a peer is root or the same user as this process.
func allowedUID(peer, self int) bool {
	return peer == 0 || peer == self
}

// lookupUID returns the UID of the named user, or -1 if it cannot be resolved.
func lookupUID(name string) int {
	u, err := user.Lookup(name)
	if err != nil {
		return -1
	}
	uid, err := strconv.Atoi(u.Uid)
	if err != nil {
		return -1
	}
	return uid
}

func peerUID(conn net.Conn) (int, error) {
	unixConn, ok := conn.(*net.UnixConn)
	if !ok {
		return -1, errors.New("connection is not a Unix socket")
	}
	rawConn, err := unixConn.SyscallConn()
	if err != nil {
		return -1, err
	}

	var (
		ucred  *syscall.Ucred
		getErr error
	)
	if err := rawConn.Control(func(fd uintptr) {
		ucred, getErr = syscall.GetsockoptUcred(int(fd), syscall.SOL_SOCKET, syscall.SO_PEERCRED)
	}); err != nil {
		return -1, err
	}
	if getErr != nil {
		return -1, getErr
	}
	return int(ucred.Uid), nil
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func defaultRuntimeDir() string {
	if d := os.Getenv("XDG_RUNTIME_DIR"); d != "" {
		return filepath.Join(d, "rclone-config-proxy")
	}
	return "/dev/shm/rclone-config-proxy"
}

func defaultSockPath() string {
	return filepath.Join(defaultRuntimeDir(), "proxy.sock")
}

func defaultMutablePath() string {
	if cfg := os.Getenv("XDG_CONFIG_HOME"); cfg != "" {
		return filepath.Join(cfg, "rclone", "rclone-mutable.conf")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "rclone", "rclone-mutable.conf")
}
