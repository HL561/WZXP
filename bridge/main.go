package main

// wxtlsbridge —— 给 XP 上的 wzx 用的本地 TLS 桥。
//
// 为什么需要它：wzx 的网络层走 WinInet（IE 的 schannel）。XP 的 schannel
// 有两个硬伤，且都发生在**握手阶段**，WinInet 的 SECURITY_FLAG_IGNORE_* 只作用于
// 握手之后的证书校验，救不了：
//   1) 不发 SNI —— 共享 CDN 只能返回默认站点的证书；
//   2) 协议/算法太旧 —— 现代站点常直接握手失败（错误 12157）。
// 而 Go 有自己完整的 TLS 实现，不受系统 schannel 影响。所以这里做一个只监听
// 127.0.0.1 的反向代理：本机用明文 HTTP 进来，出去用 Go 的 TLS（根证书见
// certs.go，随二进制内置），真正的证书校验一次都没省。
//
// 上游不写死：由请求头 X-Wx-Upstream 指定（如 https://api.deepseek.com），
// 这样同一个桥可以服务配置里所有引擎。

import (
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"syscall"
	"time"
)

const upstreamHeader = "X-Wx-Upstream"

var (
	listenAddr = flag.String("listen", "127.0.0.1:18781", "监听地址（只建议本机回环）")
	verbose    = flag.Bool("v", false, "打印每个转发的请求")
	parentPID  = flag.Uint("parent", 0, "父进程 PID：该进程退出（含崩溃/被杀）后本桥立即退出；0 = 不监视")
	client     *http.Client
	lastHit    time.Time
)

// hopByHop 是不该跨代理转发的头。
var hopByHop = []string{
	"Connection", "Keep-Alive", "Proxy-Authenticate", "Proxy-Authorization",
	"Te", "Trailer", "Transfer-Encoding", "Upgrade", "Content-Length",
}

func stripHop(h http.Header) {
	for _, k := range hopByHop {
		h.Del(k)
	}
}

func newClient() *http.Client {
	pool := embeddedRootPool()
	if pool == nil {
		log.Println("致命：内置根证书解析失败")
		os.Exit(2)
	}
	tr := &http.Transport{
		// 不走系统代理：本机桥应该直连。
		Proxy: nil,
		Dial: func(network, addr string) (net.Conn, error) {
			return net.DialTimeout(network, addr, 20*time.Second)
		},
		TLSHandshakeTimeout:   20 * time.Second,
		ResponseHeaderTimeout: 120 * time.Second,
		// 关掉透明 gzip：SSE 要的是原样流，且 Pascal 那边没发 Accept-Encoding。
		DisableCompression: true,
		MaxIdleConnsPerHost: 2,
		TLSClientConfig:     tlsConfig(pool),
	}
	return &http.Client{Transport: tr}
}

// watchParent 挂在父进程句柄上等它退出：内核置信号，不轮询、不占 CPU。
// 主程序正常关闭、崩溃、或被任务管理器结束，桥都会立刻跟着走，不留孤儿进程。
func watchParent(pid uint32) {
	if pid == 0 {
		return
	}
	h, err := syscall.OpenProcess(syscall.SYNCHRONIZE, false, pid)
	if err != nil {
		// 父进程已经没了，或者句柄打不开：只能退回空闲超时这条兜底路。
		log.Printf("无法监视父进程 %d（%v），本次只靠空闲超时退出", pid, err)
		return
	}
	go func() {
		// 0xFFFFFFFF = INFINITE：一直等到有信号；父进程被 /F 强杀也会置信号。
		ev, err := syscall.WaitForSingleObject(h, 0xFFFFFFFF)
		if err == nil && ev == 0 { // WAIT_OBJECT_0
			log.Printf("父进程 %d 已退出，桥随之退出", pid)
			syscall.CloseHandle(h)
			os.Exit(0)
		}
	}()
}

func main() {
	flag.Parse()
	log.SetFlags(log.Ltime)
	client = newClient()
	lastHit = time.Now()

	mux := http.NewServeMux()
	mux.HandleFunc("/__ping", func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "wxbridge ok")
	})
	mux.HandleFunc("/", handle)

	ln, err := net.Listen("tcp", *listenAddr)
	if err != nil {
		// 端口已被另一个实例占用：直接静默退出，让先起来的那个干活。
		fmt.Fprintf(os.Stderr, "监听 %s 失败：%v\n", *listenAddr, err)
		os.Exit(0)
	}
	fmt.Printf("wxtlsbridge 监听 %s（内置根证书 %d 张）\n", *listenAddr, rootCount())
	log.Printf("就绪")

	// 主程序退出就跟着退出（正常关闭、崩溃、被强杀都成立）
	watchParent(uint32(*parentPID))

	// 兜底：15 分钟没有任何请求就自退。只有「手动启动」或「父进程监视失效」
	// 才会用到这条；正常由主程序拉起的桥在父进程结束时就已退出。
	go func() {
		for {
			time.Sleep(30 * time.Second)
			if time.Since(lastHit) > 15*time.Minute {
				log.Printf("空闲超时，退出")
				os.Exit(0)
			}
		}
	}()

	srv := &http.Server{Handler: mux}
	// 不设 Read/WriteTimeout：SSE 长连接不能被写超时掐断。
	log.Fatal(srv.Serve(ln))
}

func handle(w http.ResponseWriter, r *http.Request) {
	lastHit = time.Now()

	raw := r.Header.Get(upstreamHeader)
	if raw == "" {
		http.Error(w, "缺少 "+upstreamHeader+" 头", http.StatusBadRequest)
		return
	}
	if !strings.Contains(raw, "://") {
		raw = "https://" + raw
	}
	target, err := url.Parse(raw)
	if err != nil || target.Host == "" {
		http.Error(w, "上游地址无效："+raw, http.StatusBadRequest)
		return
	}
	if target.Scheme != "https" && target.Scheme != "http" {
		http.Error(w, "不支持的协议："+target.Scheme, http.StatusBadRequest)
		return
	}
	target.Path = singleJoin(target.Path, r.URL.Path)
	target.RawQuery = r.URL.RawQuery

	outReq, err := http.NewRequest(r.Method, target.String(), r.Body)
	if err != nil {
		http.Error(w, "构造上游请求失败："+err.Error(), http.StatusBadGateway)
		return
	}
	// 手抄一遍头（Go 1.10 还没有 Header.Clone，而桥要能编进 XP 能跑的 386 版）。
	outReq.Header = make(http.Header, len(r.Header))
	for k, vs := range r.Header {
		for _, v := range vs {
			outReq.Header.Add(k, v)
		}
	}
	stripHop(outReq.Header)
	outReq.Header.Del(upstreamHeader)
	outReq.Header.Del("Host")
	outReq.Host = target.Host
	// 把长度透传下去：有些网关不接受 chunked 的 POST。
	if r.ContentLength > 0 {
		outReq.ContentLength = r.ContentLength
	}
	if outReq.Header.Get("User-Agent") == "" {
		outReq.Header.Set("User-Agent", "wzx/1.0 (wxtlsbridge)")
	}

	if *verbose {
		log.Printf("%s %s", r.Method, target.String())
	}

	resp, err := client.Do(outReq)
	if err != nil {
		// 这里是最好的诊断点：TLS 失败的原因会原样打出来。
		msg := err.Error()
		log.Printf("上游失败 %s：%s", target.Host, msg)
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.WriteHeader(http.StatusBadGateway)
		io.WriteString(w, "桥接上游失败："+msg)
		return
	}
	defer resp.Body.Close()

	stripHop(resp.Header)
	for k, vs := range resp.Header {
		for _, v := range vs {
			w.Header().Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)

	flusher, _ := w.(http.Flusher)
	if flusher != nil {
		flusher.Flush() // 先把响应头推过去，SSE 才能尽快开始
	}

	buf := make([]byte, 4096)
	for {
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := w.Write(buf[:n]); werr != nil {
				return // 客户端断了（用户点了停止）
			}
			if flusher != nil {
				flusher.Flush()
			}
		}
		if rerr != nil {
			return
		}
	}
}

// singleJoin 拼上上游前缀路径与请求路径，保证只有恰好一个斜杠。
func singleJoin(base, p string) string {
	if base == "" {
		base = "/"
	}
	if p == "" {
		p = "/"
	}
	return strings.TrimRight(base, "/") + "/" + strings.TrimLeft(p, "/")
}
