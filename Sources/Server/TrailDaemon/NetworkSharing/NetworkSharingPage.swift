import Foundation

/// The page a device opens from the QR code, served by this Mac alone: no request leaves the local network.
/// It looks like the pairing page of the Trail site. Its text is in the device's language.
enum NetworkSharingPage {
    /// `namedAddress` is the same address by this Mac's name, which survives a new IP. The page offers it when
    /// the device can reach this Mac that way: some Wi-Fi networks block it. `checkURL` answers only through the
    /// proxy. A device that was used before may be ready already (`wasUsed`): nothing shows until the page knows.
    static func setup(
        address: String, namedAddress: String?, checkURL: String, kind: NetworkSharingDevice.Kind,
        wasUsed: Bool, language: String
    ) -> String {
        let text = Text(acceptLanguage: language)
        let where_ = kind == .android ? text.androidPath : text.iosPath
        let paste = kind == .android ? text.androidPaste : text.iosPaste
        return document(text, """
        <div id="steps" data-check="\(checkURL)"\(wasUsed ? " hidden" : "")>
          <h1>\(text.title)</h1>
          <p class="lead">\(text.lead)</p>
          <ol class="steps">
            <li><span class="n">1</span><div>
              <p class="step-title">\(text.copyTitle)</p>
              <p class="step-text address" id="address"\(namedAddress.map { " data-named=\"\($0)\"" } ?? "")>\(address)</p>
              <button class="button" id="copy" type="button" data-copied="\(text.copied)">\(text.copy)</button>
            </div></li>
            <li><span class="n">2</span><div>
              <p class="step-title">\(text.openTitle)</p><p class="step-text">\(where_)</p>
            </div></li>
            <li><span class="n">3</span><div>
              <p class="step-title">\(text.pasteTitle)</p><p class="step-text">\(paste)</p>
            </div></li>
          </ol>
        </div>
        <div id="ready" hidden>
          <h1>\(text.readyTitle)</h1>
          <p class="lead">\(text.readyLead)</p>
          <p class="lead">\(text.readyNote)</p>
        </div>
        <script>\(script)</script>
        """)
    }

    static func expired(language: String) -> String {
        let text = Text(acceptLanguage: language)
        return document(text, "<h1>\(text.expiredTitle)</h1><p class=\"lead\">\(text.expiredLead)</p>")
    }

    /// Android may keep the previous automatic proxy of a connection until it joins the Wi-Fi again, hence its
    /// last step.
    fileprivate struct Text {
        let language, title, lead, copyTitle, copy, copied, openTitle, pasteTitle: String
        let iosPath, iosPaste, androidPath, androidPaste: String
        let readyTitle, readyLead, readyNote, expiredTitle, expiredLead: String

        static let english = Text(
            language: "en",
            title: "Use the Mac’s&nbsp;network",
            lead: "The address below is for this device only.",
            copyTitle: "Copy the address",
            copy: "Copy Address",
            copied: "Address Copied",
            openTitle: "Open the Wi-Fi proxy settings",
            pasteTitle: "Paste and save",
            iosPath: "Settings › Wi-Fi › ⓘ next to the connected network › Configure Proxy › Automatic.",
            iosPaste: "Paste it in URL and tap Save. Then come back here to check.",
            androidPath: "Settings › Network &amp; internet › Internet › the network’s gear › the pencil › "
                + "Advanced options › Proxy › Proxy Auto-Config. Names vary by manufacturer.",
            androidPaste: "Paste it in PAC URL and tap Save. Turn Wi-Fi off and on, then come back here to check.",
            readyTitle: "All&nbsp;Set",
            readyLead: "This device now uses the Mac’s network. You can close this page.",
            readyNote: "When you no longer need it, turn off the Wi-Fi proxy. "
                + "While the Mac is off, pages may take longer to open.",
            expiredTitle: "Scan the code&nbsp;again",
            expiredLead: "This link expired or was already used. Scan the new QR code in Trail on the Mac."
        )

        static let portuguese = Text(
            language: "pt-BR",
            title: "Use a rede do&nbsp;Mac",
            lead: "O endereço abaixo é só deste dispositivo.",
            copyTitle: "Copie o endereço",
            copy: "Copiar Endereço",
            copied: "Endereço Copiado",
            openTitle: "Abra o proxy do Wi-Fi",
            pasteTitle: "Cole e salve",
            iosPath: "Ajustes › Wi-Fi › ⓘ na rede conectada › Configurar Proxy › Automático.",
            iosPaste: "Cole em URL e toque em Salvar. Depois volte aqui para conferir.",
            androidPath: "Configurações › Rede e internet › Internet › engrenagem da rede › lápis › "
                + "Opções avançadas › Proxy › Configuração automática. Os nomes variam com o fabricante.",
            androidPaste: "Cole em URL do PAC e toque em Salvar. Desligue e ligue o Wi-Fi e volte aqui para conferir.",
            readyTitle: "Tudo&nbsp;Pronto",
            readyLead: "Este dispositivo já usa a rede do Mac. Pode fechar esta página.",
            readyNote: "Quando não precisar mais, desative o proxy do Wi-Fi. "
                + "Com o Mac desligado, as páginas podem demorar para abrir.",
            expiredTitle: "Escaneie o código&nbsp;novamente",
            expiredLead: "Este link expirou ou já foi usado. Escaneie o novo QR code no Trail do Mac."
        )

        static let chinese = Text(
            language: "zh-Hans",
            title: "使用Mac的网络",
            lead: "以下地址仅供这台设备使用。",
            copyTitle: "拷贝地址",
            copy: "拷贝地址",
            copied: "地址已拷贝",
            openTitle: "打开Wi-Fi代理设置",
            pasteTitle: "粘贴并保存",
            iosPath: "设置 › Wi-Fi › 已连接网络旁的ⓘ › 配置代理 › 自动。",
            iosPaste: "粘贴到“URL”，然后轻点“保存”。完成后返回此页面检查。",
            androidPath: "设置 › 网络和互联网 › 互联网 › 网络旁的齿轮 › 铅笔 › 高级选项 › 代理 › "
                + "自动配置代理。名称可能因制造商而异。",
            androidPaste: "粘贴到“PAC网址”，然后点按“保存”。关闭再打开Wi-Fi，然后返回此页面检查。",
            readyTitle: "已就绪",
            readyLead: "这台设备现在使用Mac的网络。你可以关闭此页面。",
            readyNote: "不再需要时，请关闭Wi-Fi代理。"
                + "Mac关机时，网页打开可能较慢。",
            expiredTitle: "请重新扫描二维码",
            expiredLead: "此链接已过期或已被使用。请扫描Mac上Trail中的新二维码。"
        )
    }

    private static func document(_ text: Text, _ content: String) -> String {
        """
        <!doctype html>
        <html lang="\(text.language)">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="dark">
        <meta name="theme-color" content="#0b0c0e">
        <title>Trail</title>
        <style>\(style)</style>
        </head>
        <body><main>\(mark)\(content)</main></body>
        </html>
        """
    }

    /// The Clipboard API needs https, so the address is copied from a selection. Each time the person comes back
    /// from the Wi-Fi settings, the page asks whether they have the address: through the proxy itself, and to
    /// this Mac, which knows when the device fetched its automatic proxy file.
    private static let script = """
    (function () {
      var button = document.getElementById("copy"), label = button.textContent;
      var address = document.getElementById("address"), named = address.getAttribute("data-named");
      if (named) fetch(new URL(named).origin + "/reachable", { mode: "no-cors" }).then(function () {
        address.textContent = named;
      }).catch(function () {});
      button.addEventListener("click", function () {
        var range = document.createRange(), selection = getSelection();
        range.selectNodeContents(address);
        selection.removeAllRanges(); selection.addRange(range);
        if (!document.execCommand("copy")) return;
        selection.removeAllRanges();
        button.textContent = button.getAttribute("data-copied");
        setTimeout(function () { button.textContent = label; }, 2000);
      });
      function check() {
        if (document.hidden) return;
        var steps = document.getElementById("steps");
        function show(ready) { steps.hidden = ready; document.getElementById("ready").hidden = !ready; }
        Promise.race([
          Promise.any([
            fetch(steps.getAttribute("data-check")).then(function (r) { if (!r.ok) throw r; }),
            fetch(location.pathname + "/status").then(function (r) { return r.json(); }).then(function (status) {
              if (!status.ready) throw status;
            })
          ]),
          new Promise(function (_, late) { setTimeout(late, 2000); })
        ]).then(function () { show(true); }, function () { show(false); });
      }
      document.addEventListener("visibilitychange", check);
      addEventListener("pageshow", check);
    })();
    """

    private static let mark = #"""
    <svg class="mark" viewBox="0 0 1024 1024" aria-hidden="true"><rect width="1024" height="1024" rx="230" fill="#121418"/><rect x="480" y="128" width="64" height="768" rx="32" fill="#8a5a22"/><path transform="translate(225 256)" fill="#ffb44a" fill-opacity=".72" d="M10.66 119.47c-14.21-12.72-14.21-34.96 0-47.68L81.72 8.16A32 32 0 0 1 103.07 0H540.8c29.31 0 43.2 36.12 21.44 55.76l-17.96 16.2c-14.05 12.68-14.09 34.7-.09 47.43l18.49 16.82c21.65 19.69 7.69 55.72-21.57 55.67l-438.07-.61a32 32 0 0 1-21.3-8.16z"/><path transform="translate(225 512)" fill="#ffb44a" fill-opacity=".72" d="M562.56 119.47c14.21-12.72 14.21-34.96 0-47.68L491.5 8.16A32 32 0 0 0 470.15 0H32.42C3.11 0-10.78 36.12 10.98 55.76l17.95 16.2c14.05 12.68 14.09 34.7.1 47.43l-18.5 16.82c-21.65 19.69-7.69 55.72 21.58 55.67l438.07-.61a32 32 0 0 0 21.3-8.16z"/></svg>
    """#

    private static let style = """
    :root {
      color-scheme: dark;
      --ground: #0b0c0e; --hairline: rgba(244, 239, 230, 0.14);
      --text: #f2ede4; --muted: #a8a398; --trail: #ffb44a;
      --serif: "Iowan Old Style", Georgia, "Songti SC", serif;
      --sans: -apple-system, BlinkMacSystemFont, "PingFang SC", system-ui, sans-serif;
    }
    * { box-sizing: border-box; }
    html { -webkit-text-size-adjust: 100%; }
    body {
      margin: 0; min-height: 100vh; min-height: 100svh; display: grid; place-items: center;
      padding: max(32px, env(safe-area-inset-top)) 24px max(32px, env(safe-area-inset-bottom));
      font: 16px/1.5 var(--sans); color: var(--text); background: var(--ground); -webkit-font-smoothing: antialiased;
    }
    main { width: 100%; }
    @media (min-width: 600px) { main { max-width: 520px; } }
    p { margin: 0; }
    .mark { display: block; width: 56px; height: 56px; margin-bottom: 20px; }
    h1 { font: 500 32px/1.1 var(--serif); letter-spacing: -0.015em; margin: 0 0 12px; }
    .lead { color: var(--muted); margin-bottom: 28px; }
    .steps { list-style: none; margin: 0; padding: 0; }
    .steps li {
      display: grid; grid-template-columns: 28px minmax(0, 1fr); gap: 14px; padding: 18px 0;
      border-top: 1px solid var(--hairline);
    }
    .n {
      width: 28px; height: 28px; border-radius: 50%; display: grid; place-items: center; font-size: 13px;
      font-weight: 600; color: var(--trail); border: 1px solid color-mix(in srgb, var(--trail) 45%, transparent);
    }
    .step-title { font-weight: 600; margin-top: 2px; }
    .step-text { color: var(--muted); font-size: 15px; margin-top: 2px; }
    .address { overflow-wrap: anywhere; -webkit-user-select: all; user-select: all; }
    .button {
      display: block; width: 100%; margin-top: 14px; padding: 14px 18px; border: 0; border-radius: 14px;
      font: 600 16px/1.5 var(--sans); background: var(--trail); color: var(--ground);
      transition: transform 120ms ease, filter 120ms ease;
    }
    .button:active { transform: scale(0.98); filter: brightness(0.92); }
    .button:focus-visible { outline: 2px solid var(--trail); outline-offset: 3px; }
    html:lang(zh-Hans) h1 { font-family: var(--sans); font-weight: 600; letter-spacing: 0; }
    [hidden] { display: none !important; }
    @media (prefers-reduced-motion: reduce) { .button { transition: none; } }
    """
}

private extension NetworkSharingPage.Text {
    /// The first language of the device that the page has; English otherwise.
    init(acceptLanguage: String) {
        let tags = acceptLanguage.lowercased().split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let first = tags.first { tag in ["en", "pt", "zh"].contains { tag.hasPrefix($0) } } ?? "en"
        self = first.hasPrefix("pt") ? .portuguese : first.hasPrefix("zh") ? .chinese : .english
    }
}
