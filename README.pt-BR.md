# Trail

[![Última versão](https://img.shields.io/github/v/release/ailtonvivaz/trail)](https://github.com/ailtonvivaz/trail/releases/latest)
[![Licença: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue)](LICENSE)
[![macOS 26.3+, Apple silicon](https://img.shields.io/badge/macOS-26.3%2B%20%C2%B7%20Apple%20silicon-black)](https://gettrail.dev)
[![Trail Remote no TestFlight](https://img.shields.io/badge/Trail%20Remote-TestFlight-blue)](https://testflight.apple.com/join/d6vz8WXF)
[![Servidor MCP do Trail no Glama](https://glama.ai/mcp/servers/ailtonvivaz/trail/badges/score.svg)](https://glama.ai/mcp/servers/ailtonvivaz/trail)

O Trail roda, inspeciona e automatiza dispositivos iOS e Android (simuladores, emuladores e dispositivos físicos) a partir de um Mac, e tudo o que o app faz também está disponível para agentes de IA pela CLI e por um servidor MCP.

[Site](https://gettrail.dev)

<img src="docs/assets/hero.webp" alt="Trail para Mac: a barra lateral de dispositivos, um simulador de iPhone 17 Pro rodando o Bean, um app de café de exemplo, e o inspetor Elements mostrando a árvore de acessibilidade ao vivo." width="1280">

[English](README.md) | [Português (Brasil)](README.pt-BR.md) | [简体中文](README.zh-CN.md)

## Instalação

Trail Desktop (o app para Mac, com a ferramenta de linha de comando `trail` e o servidor MCP dentro dele):

```sh
brew install --cask ailtonvivaz/tap/trail
```

Ou baixe [Trail.dmg](https://github.com/ailtonvivaz/trail/releases/latest/download/Trail.dmg) e arraste o Trail para Aplicativos.

Baixe o [Trail Remote para iPhone e iPad pelo TestFlight](https://testflight.apple.com/join/d6vz8WXF). Requer iOS ou iPadOS 26 ou posterior.

<!-- screenshot: docs/assets/remote.webp — pending -->

### Deixe seu agente configurar

Cole este texto no Claude Code ou no Codex. O [guia de instalação](https://gettrail.dev/install.md) orienta o agente a instalar e configurar o Trail:

```text
Instale o Trail neste Mac e conecte-o a você. Siga https://gettrail.dev/install.md
```

## Requisitos

- Um Mac com Apple Silicon e macOS 26.3 ou posterior.
- Xcode para trabalhar com o iOS Simulator; o Android SDK para emuladores e dispositivos Android.
- Trail Remote: iOS ou iPadOS 26.0 ou posterior.
- iPhone e iPad físicos: iOS 17 ou posterior (testado no iOS 26 e 27). Wi-Fi após pareamento por cabo validado no iOS 27.
- Android físico: Android 8.0 (API 26) ou posterior, por USB ou depuração sem fio.
- Controle completo do VoiceOver em aparelhos Apple físicos exige iOS 27 ou posterior.
- Instala arquivos `.app`, `.ipa` e `.apk`. Android App Bundles (`.aab`) não são suportados.

O Homebrew verifica apenas a versão principal do macOS: ele pode instalar o Trail no 26.0–26.2, mas o app exige **macOS 26.3 ou posterior**.

## Conectar um agente

Na primeira abertura, o onboarding do Trail Desktop conecta o Claude Code ou o Codex pela página Agentes. Para registrar o servidor MCP e instalar a skill do Trail pelo terminal:

```sh
trail integrations connect claude-code
trail integrations install-skill claude-code
```

Troque `claude-code` por `codex` para usar o Codex. Para outros clientes MCP, registre `trail mcp` como servidor local via stdio.

O Trail mantém essas skills atualizadas e substitui qualquer edição; para personalizar, crie a sua própria skill ao lado delas.

## Como usar

```sh
trail devices list                                  # dispositivos que o Trail enxerga
trail app launch com.example.app --device <device>  # abre um app
trail snapshot --app com.example.app --device <device>  # lê a tela, uma linha por elemento
trail tap "Sign in" --app com.example.app --device <device>  # toca por ID de acessibilidade ou texto visível
trail screen image screen.png --device <device>     # grava a tela atual em um arquivo
```

Rode `trail --help` ou `trail <comando> --help` para ver o resto.

## Compilar a partir do código-fonte

Você precisa do Xcode 27 (SDK do macOS 27) e do [XcodeGen](https://github.com/yonaskolb/XcodeGen). O app roda no macOS 26.3 ou posterior.

```sh
swift build                                    # targets de biblioteca
swift build --package-path Executables         # trail e traild
Apps/TrailDesktop/Scripts/generate-project.sh  # depois abra Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailRemote/Scripts/generate-project.sh
```

O repositório não carrega nenhum time da Apple. Builds Debug para Mac e para o iOS Simulator funcionam como estão; rodar em um iPhone físico exige o seu próprio time. Veja [Apps/Signing.xcconfig](Apps/Signing.xcconfig).

## Privacidade

O Trail não tem analytics no app. Ele verifica atualizações no GitHub pelo Sparkle.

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
