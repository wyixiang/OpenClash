# OpenClash 的 biu 出口监测

脚本适用于 OpenClash 0.48 的 OpenWrt 旁路由。它使用路由器上已有的 Mihomo 控制器、Ruby YAML、`ucode`、`jsonfilter`、`curl` 和 `flock`。控制器地址为 `127.0.0.1`，端口可在 `guard.conf` 指定。程序在路由器本机读取当前配置里的控制器凭据。

## 安装和核对

1. 将此目录复制到路由器。按实际配置填写 `guard.conf` 的主选择器和自动组选项。故障接管组沿用自动组的候选节点。
2. 从路由器上运行 `sh install.sh check`。脚本会基于生效配置生成候选文件，再用该路由器的 Mihomo 校验。
3. 校验成功后运行 `sh install.sh apply`。脚本备份目前的运行配置和覆写脚本，将候选配置交给运行中的 Mihomo，并注册独立服务。备份位于 `/etc/openclash/biu-router-backups/`。
4. 查看 `/etc/init.d/openclash-biu status` 和 `/tmp/openclash-biu/events.jsonl`。自定义开关保存在 `/etc/openclash/biu-router.conf`。

## 行为

- 每约 30 秒从当前实际节点探测两个 HTTPS 端点，验证预期的 HTTP 204。连续两次失败时记录出口不可用。主组选择自动选点时，最多验证三个备选，只有通过的节点才会接管。正常自动出口重新通过验证后，经过冷却期再交还。
- 运行日志补充结构化的 DNS、TLS、超时和关闭事件，并记录自动切换的原因及前后节点。默认日志在路由器本地轮转，保留当前和上一份日志。请求 URL、认证头和订阅链接不会写入事件。
- 订阅刷新默认关闭，使用当前已配置的 HTTPS 订阅和节点筛选条件。它保留本机分流配置，先在独立 Mihomo 中验证候选，再更新配置；正式控制器加载失败时恢复原配置。当前支持把节点直接写在 YAML 中的订阅。开启前应核对 OpenClash 的自动订阅未运行，避免并行换配置。

## 订阅预检

在路由器上用单独的临时配置和状态目录先预检。预检会下载订阅并探测，但不会替换运行配置。看到 `subscription_validated` 后，可在正式配置启用 `SUBSCRIPTION_ENABLED=1` 并重启守护服务。刷新间隔由 `SUBSCRIPTION_INTERVAL` 设置，单位是秒。

```sh
check_dir=$(mktemp -d)
sed 's/^SUBSCRIPTION_ENABLED=.*/SUBSCRIPTION_ENABLED=1/' \
    /etc/openclash/biu-router.conf > "$check_dir/guard.conf"
BIU_ROUTER_CONF="$check_dir/guard.conf" BIU_ROUTER_STATE_DIR="$check_dir" \
    SUBSCRIPTION_CHECK_ONLY=1 /bin/sh /usr/share/openclash-biu/guard.sh once
grep subscription_ "$check_dir/events.jsonl"
```

停止功能时可执行 `/etc/init.d/openclash-biu stop`。若主选择器正在使用 `biu-故障接管`，可在控制面板切回原自动组或选定节点。运行配置和覆写脚本可从安装时输出的备份目录恢复。
