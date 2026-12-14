# alpineargo
alpine argo install

Cloudflare Dashboard 必須開啟：

    Network → WebSockets: ON（VLESS+WS 必需）
    Network → gRPC: ON（NaiveProxy 必需）
    SSL/TLS 模式：Full



```
wget -qO- https://raw.githubusercontent.com/jake712/alpineargo/main/argo.sh && sh argo.sh
```
