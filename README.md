# alpineargo
alpine argo install

Cloudflare Dashboard 必須開啟：

    Network → WebSockets: ON（VLESS+WS 必需）
    SSL/TLS 模式：Full



```
bash <(wget -qO- -o- https://raw.githubusercontent.com/jake712/alpineargo/main/3.sh )
```
如果vps重開機，關閉了argo tunnel 可用這指令重開
```
xset restart
```
