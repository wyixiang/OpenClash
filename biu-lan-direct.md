# 家用旁路由上的 biu 节点入口直连

如果一台设备通过 OpenClash 旁路由接入 Wi‑Fi，同时运行 biu，OpenClash 的兜底规则可能把 biu 发往自身节点的连接再次送进代理。先在 OpenClash 日志里确认故障连接的源 IP、目标地址和端口，以及它是否命中 `MATCH` 并走代理。再比较同一节点直连和经过 OpenClash 时能否完成 TLS 握手。

在 OpenClash 的**优先自定义规则**中，为该设备访问节点入口的连接设置 `DIRECT`。下面是示例。用本机配置的实际值替换示例源 IP、节点域名、真实 IPv4 和订阅端口范围。每个入口分别添加域名和真实 IP 规则。

```yaml
rules:
- 'AND,((SRC-IP-CIDR,192.168.50.10/32),(DOMAIN,entry1.example.com)),DIRECT'
- 'AND,((SRC-IP-CIDR,192.168.50.10/32),(IP-CIDR,203.0.113.10/32,no-resolve),(DST-PORT,30001-30050)),DIRECT'
```

在 OpenClash 中启用「自定义规则」，将条目加入现有 `rules:` 列表。版本 0.48.002 的优先文件是 `/etc/openclash/custom/openclash_custom_rules.list`，对应开关是 `openclash.config.enable_custom_clash_rules`。先备份自定义规则，再用正在运行的 Mihomo 版本校验含新规则的配置。应用后确认该设备访问入口域名和真实 IP 时都命中 `DIRECT`，再通过 biu 访问实际目标。如果节点服务商更换 IP，重新核对真实 IP 规则。[OpenClash 规则处理](https://github.com/vernesong/OpenClash/blob/master/luci-app-openclash/root/usr/share/openclash/yml_rules_change.sh) · [Mihomo 路由规则](https://wiki.metacubex.one/en/config/rules/)
