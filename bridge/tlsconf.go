package main

// 与桥配套的两个小工具：TLS 配置与内置根证书数量统计。

import (
	"crypto/tls"
	"crypto/x509"
)

// tlsConfig 用内置根证书池做真实校验。
// 不设 InsecureSkipVerify：这里必须验通才算过，否则桥就成了中间人跳板。
func tlsConfig(pool *x509.CertPool) *tls.Config {
	return &tls.Config{
		RootCAs:    pool,
		MinVersion: tls.VersionTLS10, // 兼容性上限：老站点还能连，但不降到 SSLv3
	}
}

// rootCount 返回内置根证书池里的证书数，仅用于启动时打印。
func rootCount() int {
	if p := embeddedRootPool(); p != nil {
		return len(p.Subjects())
	}
	return 0
}
