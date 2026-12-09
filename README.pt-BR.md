# Trail

O Trail roda, inspeciona e automatiza dispositivos iOS e Android (simuladores, emuladores e dispositivos físicos) a partir de um Mac, e tudo o que o app faz também está disponível para agentes de IA pela CLI e por um servidor MCP.

<!-- screenshot: pending -->

[English](README.md) | [Português (Brasil)](README.pt-BR.md) | [简体中文](README.zh-CN.md)

## Instalação

Trail Desktop (o app para Mac, com a ferramenta de linha de comando `trail` e o servidor MCP dentro dele):

```sh
brew install --cask ailtonvivaz/tap/trail
```

Ou baixe o DMG em [GitHub Releases](https://github.com/ailtonvivaz/trail/releases) e arraste o Trail para Aplicativos.

O Trail Remote (iPhone e iPad) está no TestFlight: <!-- testflight link pending -->

## Requisitos

- Um Mac com Apple Silicon e macOS 26.3 ou posterior.
- Xcode para trabalhar com o iOS Simulator; o Android SDK para emuladores e dispositivos Android.
- Trail Remote: iOS ou iPadOS 26.0 ou posterior.

## Como usar

```sh
trail devices list                                  # dispositivos que o Trail enxerga
trail app launch com.example.app --device <device>  # abre um app
trail snapshot --app com.example.app --device <device>  # lê a tela, uma linha por elemento
trail tap "Sign in" --app com.example.app --device <device>  # toca por ID de acessibilidade ou texto visível
trail screen image screen.png --device <device>     # grava a tela atual em um arquivo
```

Rode `trail --help` ou `trail <comando> --help` para ver o resto. Para conectar um agente de IA, rode `trail integrations install-skill claude-code` (ou `codex`) e registre `trail mcp` como servidor MCP no seu agente.

## Compilar a partir do código-fonte

Você precisa do Xcode 27 (SDK do macOS 27) e do [XcodeGen](https://github.com/yonaskolb/XcodeGen). O app roda no macOS 26.3 ou posterior.

```sh
swift build                                    # targets de biblioteca
swift build --package-path Executables         # trail e traild
Apps/TrailDesktop/Scripts/generate-project.sh  # depois abra Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailRemote/Scripts/generate-project.sh
```

O repositório não carrega nenhum time da Apple. Builds Debug para Mac e para o iOS Simulator funcionam como estão; rodar em um iPhone físico exige o seu próprio time. Veja [Apps/Signing.xcconfig](Apps/Signing.xcconfig).

## Status do projeto

O Trail está na versão 0.x e muda rápido. Nomes de comandos, tools MCP, contratos de protocolo e formatos de arquivo podem mudar entre versões; toda mudança desse tipo aparece em "Breaking changes" nas notas de release. Já dá para usar hoje para controlar simuladores, emuladores e aparelhos a partir de agentes e scripts. Se você automatiza em cima dele, fixe uma versão.

## Contribuindo

- Trabalhar com um agente de código é o recomendado: o [AGENTS.md](AGENTS.md) e as skills em `.claude/skills` guiam o agente.
- Relatos de bug e pull requests de correção são bem-vindos, com um teste que falha antes da correção e passa depois.
- Para uma funcionalidade nova, abra uma proposta antes; depois de aceita, qualquer pessoa pode mandar o pull request.
- Traduções, inclusive de idiomas novos, são bem-vindas por pull request.
- Leia o [CONTRIBUTING.md](CONTRIBUTING.md) antes de abrir um pull request.

## Licença

O Trail é licenciado sob a Apache License 2.0. Veja [LICENSE](LICENSE).
