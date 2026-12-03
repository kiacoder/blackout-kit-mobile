"""Pinned, emulator-only Mihomo direct TUN experiment.

Android VpnService has already selected the app UIDs and installed routes.
Never ask a sandboxed Android app to read /data/system/packages.xml.
Refuse native UID/package/automatic route controls on inherited descriptors.
"""
import argparse
import hashlib
import json
from pathlib import Path

FILES = {
    "main.go": (
        "3ea4798bd885586fd976b8865b28f0250d40f2d97c0850beb90d0c9646f53d17",
        "func main() {",
        """var blackoutProtectName string

func main() {
    if blackoutProtectName != "" {
        dialer.DefaultSocketHook = blackoutProtectSocket
    }
""",
    ),
    "listener/sing_tun/server_android.go": (
        "758f149f0c296d9f2d3acbb2559f00e078bc7b019dfccc03be14a709e6ecc7c9",
        "func (l *Listener) buildAndroidRules(tunOptions *tun.Options) error {\n",
        """func (l *Listener) buildAndroidRules(tunOptions *tun.Options) error {
    if tunOptions.FileDescriptor > 0 {
        if tunOptions.AutoRoute || l.options.AutoDetectInterface ||
            len(tunOptions.IncludeAndroidUser) != 0 ||
            len(tunOptions.IncludePackage) != 0 || len(tunOptions.ExcludePackage) != 0 ||
            len(tunOptions.IncludeUID) != 0 || len(tunOptions.ExcludeUID) != 0 {
            return errors.New("inherited TUN requires Android-managed routes and app selection")
        }
        return nil
    }
""",
    ),
    "listener/listener.go": (
        "1a11cda3fb4a87875d817fe29f1e79973cb8cb6eeccc0ae5e22db15df1277758",
        'log.Errorln("Start TUN listening error: %s", err.Error())',
        '''if tunConf.FileDescriptor > 0 {
                // No successful startup when the inherited TUN failed.
                log.Fatalln("Inherited TUN initialization failed")
            }
            log.Errorln("Start TUN listening error: %s", err.Error())''',
    ),
}


def add_hook_trace(content):
    """Instrument only the separately built emulator diagnostic overlay."""
    def replace(old, new):
        nonlocal content
        if content.count(old) != 1:
            raise ValueError("Unexpected hook trace layout")
        content = content.replace(old, new, 1)

    replace('    "time"', '    "time"\n    "sync"')
    replace('        dialer.DefaultSocketHook = blackoutProtectSocket',
            """        // Exclusive, app-private synthetic lab trace. No raw fd, address or error text.
        if configFile == "" {
            log.Fatalln("Missing diagnostic configuration path")
        }
        var traceErr error
        blackoutTraceFile, traceErr = os.OpenFile(configFile+".hook-trace", os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
        if traceErr != nil {
            log.Fatalln("Cannot create private hook trace")
        }
        blackoutTrace('I')
        dialer.DefaultSocketHook = blackoutProtectSocket""")
    replace('    var protectErr error\n    controlErr := raw.Control(func(fd uintptr) {',
            "    blackoutTrace('E')\n    var protectErr error\n    controlErr := raw.Control(func(fd uintptr) {\n        blackoutTrace('C')")
    replace('if err != nil { protectErr = err; return }', "if err != nil { blackoutTrace('D'); protectErr = err; return }\n        blackoutTrace('U')")
    replace('if !ok { protectErr = fmt.Errorf("invalid protector transport"); return }',
            """if !ok { blackoutTrace('T'); protectErr = fmt.Errorf("invalid protector transport"); return }""")
    replace('if err != nil || n != 1 { protectErr = fmt.Errorf("socket protection request failed"); return }',
            """if err != nil || n != 1 { blackoutTrace('W'); protectErr = fmt.Errorf("socket protection request failed"); return }
        blackoutTrace('S')""")
    replace('            protectErr = fmt.Errorf("socket protection denied")',
            """            blackoutTrace('R')
            protectErr = fmt.Errorf("socket protection denied")
        } else {
            blackoutTrace('A')""")
    replace('    if controlErr != nil { return controlErr }',
            "    if controlErr != nil { blackoutTrace('X'); return controlErr }")
    content += """
var blackoutTraceFile *os.File
var blackoutTraceMu sync.Mutex
var blackoutTraceCount int

func blackoutTrace(stage byte) {
    blackoutTraceMu.Lock()
    defer blackoutTraceMu.Unlock()
    // Cap diagnostics even on sustained or malicious traffic. No retries,
    // error text, destinations, or fd values. Failure never grants a dial.
    if blackoutTraceFile == nil || blackoutTraceCount >= 256 {
        return
    }
    blackoutTraceCount++
    _, _ = blackoutTraceFile.Write([]byte{stage})
}
"""
    return content


def move_readiness_after_config(main, listener):
    """Candidate: publish once after the complete initial configuration."""
    anchor = '\tif err := hub.Parse(configBytes, options...); err != nil {\n\t\tlog.Fatalln("Parse config error: %s", err.Error())\n\t}\n'
    if main.count(anchor) != 1:
        raise ValueError("Unexpected initial configuration boundary")
    imports = '\t"github.com/metacubex/mihomo/log"\n'
    if main.count(imports) != 1:
        raise ValueError("Unexpected readiness imports")
    main = main.replace(imports, imports + '\t"github.com/metacubex/mihomo/listener"\n\t"github.com/metacubex/mihomo/tunnel"\n', 1)
    main = main.replace(anchor, anchor + """    if blackoutProtectName != "" {
        if tunnel.Status() != tunnel.Running {
            log.Fatalln("Inherited TUN tunnel is not running")
        }
        if err := listener.BlackoutPublishInheritedTunReady(); err != nil {
            log.Fatalln("Inherited TUN readiness publication failed")
        }
    }
""", 1)
    start = '\tif tunConf.FileDescriptor > 0 {\n        // The parent owns a unique private config path for this session.'
    end = '\n\tlog.Infoln("[TUN] Tun adapter listening at: %s", tunLister.Address())'
    if listener.count(start) != 1 or listener.count(end) != 1:
        raise ValueError("Unexpected early readiness layout")
    a = listener.index(start)
    b = listener.index(end, a)
    listener = listener[:a] + listener[b:]
    imports = '\t"net"\n'
    if listener.count(imports) != 1:
        raise ValueError("Unexpected listener import layout")
    listener = listener.replace(imports, imports + '\t"fmt"\n', 1) if '"fmt"' not in listener else listener
    listener += """
// Publish only after hub.Parse has applied the complete configuration and
// the caller has checked tunnel.Running. Do not equate stack creation with
// readiness to admit ordinary TCP/UDP traffic.
func BlackoutPublishInheritedTunReady() error {
    tunMux.Lock()
    defer tunMux.Unlock()
    if tunLister == nil || !LastTunConf.Enable || LastTunConf.FileDescriptor <= 0 {
        return fmt.Errorf("inherited TUN not active")
    }
    marker, err := os.OpenFile(C.Path.Config()+".tun-ready", os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
    if err != nil { return err }
    _, writeErr := marker.WriteString("ready\\n")
    closeErr := marker.Close()
    if writeErr != nil { return writeErr }
    return closeErr
}
"""
    return main, listener


def prepare(source: Path, output: Path, hook_trace=False, ready_after_config=False) -> Path:
    source, output = source.resolve(), output.resolve()
    if ready_after_config and not hook_trace:
        raise ValueError("Readiness candidate requires separate hook-trace lab")
    replacement = {}
    for relative, (pin, anchor, patch) in FILES.items():
        original = source / relative
        data = original.read_bytes().replace(b"\r\n", b"\n")
        if hashlib.sha256(data).hexdigest() != pin:
            raise ValueError(f"Unreviewed Mihomo input: {relative}")
        content = data.decode()
        if content.count(anchor) != 1:
            raise ValueError(f"Unexpected layout: {relative}")
        target = output / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        content = content.replace(anchor, patch, 1)
        if relative == "main.go":
            content = content.replace('"github.com/metacubex/mihomo/component/age"', '"github.com/metacubex/mihomo/component/age"\n    "github.com/metacubex/mihomo/component/dialer"\n    "time"', 1)
            content = content.replace("flag.Parse()", 'flag.StringVar(&blackoutProtectName, "blackout-protect", "", "private Android socket protection broker")\n    flag.Parse()', 1)
            content += """
// Pass the socket itself, not a process-local fd integer. A missing or rejected
// acknowledgement fails the original dial; never fall back to an unmarked fd.
func blackoutProtectSocket(network, address string, raw syscall.RawConn) error {
    var protectErr error
    controlErr := raw.Control(func(fd uintptr) {
        conn, err := net.DialTimeout("unix", "@"+blackoutProtectName, 2*time.Second)
        if err != nil { protectErr = err; return }
        defer conn.Close()
        conn.SetDeadline(time.Now().Add(2*time.Second))
        unixConn, ok := conn.(*net.UnixConn)
        if !ok { protectErr = fmt.Errorf("invalid protector transport"); return }
        n, _, err := unixConn.WriteMsgUnix([]byte{1}, syscall.UnixRights(int(fd)), nil)
        if err != nil || n != 1 { protectErr = fmt.Errorf("socket protection request failed"); return }
        response := []byte{0}
        if _, err = io.ReadFull(conn, response); err != nil || response[0] != 1 {
            protectErr = fmt.Errorf("socket protection denied")
        }
    })
    if controlErr != nil { return controlErr }
    return protectErr
}
"""
        if relative == "main.go" and hook_trace:
            content = add_hook_trace(content)
        if relative == "listener/listener.go":
            imports = '\t"net"\n'
            ready = '\ttunLister = lister\n'
            if content.count(imports) != 1 or content.count(ready) != 1:
                raise ValueError("Unexpected direct readiness layout")
            content = content.replace(imports, imports + '\t"os"\n', 1)
            content = content.replace(ready, ready + """	if tunConf.FileDescriptor > 0 {
        // The parent owns a unique private config path for this session.
        // Publish readiness only after sing_tun.New has started its stack.
        marker, markerErr := os.OpenFile(C.Path.Config()+".tun-ready", os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
        if markerErr != nil {
            log.Fatalln("Inherited TUN readiness publication failed")
        }
        _, writeErr := marker.WriteString("ready\\n")
        closeErr := marker.Close()
        if writeErr != nil || closeErr != nil {
            log.Fatalln("Inherited TUN readiness publication failed")
        }
    }
""", 1)
        target.write_bytes(content.encode())
        replacement[str(original)] = str(target)
    if ready_after_config:
        main_file = output / "main.go"
        listener_file = output / "listener/listener.go"
        main, listener = move_readiness_after_config(main_file.read_text(), listener_file.read_text())
        main_file.write_bytes(main.encode())
        listener_file.write_bytes(listener.encode())
    manifest = output / "overlay.json"
    manifest.write_text(json.dumps({"Replace": replacement}, indent=2), encoding="utf-8")
    return manifest


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--hook-trace", action="store_true", help="separate emulator diagnostic overlay only")
    parser.add_argument("--ready-after-config", action="store_true", help="isolated readiness correction candidate")
    args = parser.parse_args()
    print(prepare(args.source, args.output, hook_trace=args.hook_trace, ready_after_config=args.ready_after_config))
