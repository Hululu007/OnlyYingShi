# 安卓正式签名（v1.0.4 起）

## 为什么以前覆盖安装冲突

v1.0.3 及以前 CI 未配置签名 Secrets，release 回退 debug 签名；每台云构建机
的 debug 密钥都不同，所以新版覆盖旧版必然报「应用签名冲突」。

## 现在的做法

- 正式 keystore（PKCS#12，RSA 2048，证书有效期 10000 天）以
  AES-256-CBC + PBKDF2(200000 次) 加密后入仓：`assets/keystore.enc.b64`。
- 解密密码与 key 别名只存 GitHub Actions Secrets：
  `ONLY_SIGNING_PASSWORD`、`ONLY_KEY_ALIAS`。明文绝不进仓库。
- CI 解密到临时目录签名；缺任一 Secret 时构建直接失败，
  绝不回退 debug 签名出包（防回归守卫）。
- 本地开发无环境变量时仍可用 debug 签名调试，但那不是正式包。

## 公开证书指纹（每版核对，必须不变）

- SHA-256: `C8:71:F3:C5:18:4F:2F:9E:5E:F8:F7:44:0B:F8:33:E9:F8:B6:2D:39:95:82:8F:B8:F0:45:AE:D5:53:E2:41:22`
- Subject: `CN=OnlyYingShi, O=OnlyYingShi, C=CN`

核对方法：`apksigner verify --print-certs app-arm64-v8a-release.apk`
输出的 SHA-256 digest 应与上行一致（去掉冒号、大小写不敏感）。

## 用户升级说明

v1.0.4 是第一版正式签名，与此前 debug 签名不同：装 v1.0.4 前需卸载旧版
一次（源配置/历史收藏会清，需重新导入源）。v1.0.4 起签名固定，
之后每版可直接覆盖升级，不再冲突。
