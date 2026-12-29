<h1 align="center">
  <a href="https://gettrail.dev/pt-br/"><img src="docs/assets/pt/banner.webp" alt="Trail. Teste apps iOS e Android no seu Mac. À mão ou com seu agente de IA. Um agente está usando um iPhone, e uma pessoa toca na tela de um Pixel." width="1000"></a>
</h1>

<p align="center">
  <a href="https://github.com/ailtonvivaz/trail/releases/latest"><img src="https://img.shields.io/github/v/release/ailtonvivaz/trail" alt="Última versão"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="Licença: Apache 2.0"></a>
  <a href="#requisitos"><img src="https://img.shields.io/badge/macOS-26.3%2B%20%C2%B7%20Apple%20silicon-black" alt="macOS 26.3 ou mais novo, Apple silicon"></a>
</p>

<p align="center">
  <a href="#início-rápido">Início rápido</a> ·
  <a href="#recursos">Recursos</a> ·
  <a href="#o-que-funciona-em-cada-aparelho">O que funciona em cada aparelho</a> ·
  <a href="#conecte-um-agente">Conecte um agente</a> ·
  <a href="#use-a-linha-de-comando">Linha de comando</a> ·
  <a href="https://gettrail.dev/pt-br/">Site</a>
</p>

<p align="center">
  <a href="README.md">English</a> · <b>Português (Brasil)</b> · <a href="README.zh-CN.md">简体中文</a>
</p>

**Simuladores, emuladores e celulares de verdade em um só app de Mac, com logs, crashes e desempenho ao lado.** Você e seu agente usam o mesmo aparelho, na mesma janela. Acompanhe cada toque, assuma com um clique e guarde o teste que ele escreveu: ele roda de novo sem IA.

Os agentes se conectam por MCP ou usam o comando `trail`. Grátis e open source, sem conta.

## Início rápido

### macOS

```sh
brew install --cask ailtonvivaz/tap/trail
```

Ou baixe o [Trail.dmg](https://github.com/ailtonvivaz/trail/releases/latest/download/Trail.dmg) e arraste o Trail para Aplicativos. O app já traz o comando `trail` e o servidor MCP.

Ou cole isto no Claude Code ou no Codex. Ele [instala o Trail](https://gettrail.dev/install.md) e se conecta sozinho:

```text
Instale o Trail neste Mac e conecte-o a você. Siga https://gettrail.dev/install.md
```

### Linux e Windows

O comando `trail` e o servidor MCP rodam no Linux x86_64 e no Windows x64, sem o app. Eles funcionam com emuladores e celulares Android e com iPhone ou iPad de verdade. Rode `trail web start` para ver o aparelho no navegador. Os simuladores iOS e o Trail Desktop precisam de um Mac. Essa versão é mais nova e menos testada, e os programas do Windows ainda não são assinados, então o Windows pode mostrar um aviso.

```sh
curl -fsSL https://gettrail.dev/install.sh | sh
```

```powershell
irm https://gettrail.dev/install.ps1 | iex
```

<details>
<summary>Detalhes da instalação</summary>

Os endereços curtos redirecionam para os instaladores no GitHub Releases. Esses comandos executam um script com as permissões da sua conta. Para conferir antes, baixe o script de uma versão específica. Se a [versão for imutável](https://docs.github.com/en/code-security/concepts/supply-chain-security/immutable-releases), verifique a cópia local com `gh release verify-asset vX.Y.Z install.sh -R ailtonvivaz/trail` (no Windows, use `install.ps1`). Substitua `X.Y.Z` pela versão escolhida. Execute a cópia verificada com `TRAIL_VERSION` definida para essa versão. O destino de `latest` pode mudar.

**Linux x86_64** exige `curl`, `tar`, `sha256sum` e `flock`. O [install.sh](scripts/install.sh) instala a CLI e o servidor MCP em `~/.local/lib/trail`. Ele cria o link `~/.local/bin/trail` quando o nome está livre e mantém o perfil do shell intacto.

**Windows x64** usa o PowerShell. O [install.ps1](scripts/install.ps1) instala a CLI e o servidor MCP em `%LOCALAPPDATA%\Programs\Trail`. Ele adiciona a pasta ao fim do PATH do usuário se outro comando não tiver prioridade. Para manter o PATH das próximas sessões, defina `$env:TRAIL_NO_MODIFY_PATH = '1'` antes de instalar.

O instalador baixa o pacote e a soma SHA-256 da mesma tag. Essa conferência detecta arquivos corrompidos. Se você já tiver a soma do pacote de uma fonte independente e confiável, defina `TRAIL_ARCHIVE_SHA256` com os 64 dígitos hexadecimais. Essa verificação cobre apenas o pacote. Confira o script antes de executá-lo.

Rode `trail doctor` para conferir a configuração. Se já existir outro comando, use o caminho completo que o instalador mostrar. `trail cli status` mostra as instalações, o comando encontrado no PATH e o destino dele. `trail integrations status` mostra qual comando os agentes usam.

Para remover o acesso pelo terminal no Linux, rode `trail cli remove` pela instalação em questão. No Windows, execute a cópia local do script com `.\install.ps1 -Remove`. Ele só remove a entrada que adicionou ao PATH. Se outro componente ainda precisar do Trail, ele continua funcionando. Para liberar espaço, confira os registros dos agentes, conclua o trabalho em andamento, rode `trail daemon stop` e apague a pasta de instalação apenas se nenhum componente a usar. Os dados ficam em outra pasta.

</details>

### Atualizações

Rode `trail update` para consultar a versão mais recente. O Trail Desktop usa o Sparkle para atualizações automáticas conforme seus ajustes, tanto pelo DMG quanto pelo Homebrew. Se o comando indicar o canal `app`, `trail update --confirm` pede ao Trail Desktop que instale a atualização. Nos canais `homebrew` e `standalone`, ele só mostra as instruções.

No Linux e no Windows, rode o instalador de novo para atualizar ou reparar a CLI. Ele prepara a nova versão inteira antes da troca e mantém os arquivos anteriores para os processos em uso. Um daemon ocupado pode continuar atendendo clientes compatíveis. Se o Trail pedir para parar um daemon antigo, termine o trabalho primeiro.

Ao abrir o Trail Desktop, a CLI que você já usava e os registros dos agentes ficam como estavam. O app do Mac traz o próprio comando. Se o DMG e o Homebrew apontarem para o mesmo app, ele aparece uma vez. Para mudar a instalação de um agente, rode `trail integrations connect codex` pela cópia desejada. Edite ajustes personalizados no próprio agente.

## Recursos

<img src="docs/assets/pt/window.webp" alt="Trail Desktop com um simulador de iPhone 17 Pro rodando o app de uma cafeteria de exemplo. O Claude Code está usando o aparelho, há um botão Assumir embaixo do celular, e o painel Rede lista cada chamada." width="1000">

- **Inspecione:** chamadas de rede, logs, crashes, desempenho, elementos e dados salvos pelo app, ao vivo, ao lado do aparelho.
- **Automatize:** seu agente e seus scripts tocam pelo nome, não por coordenadas, e cada toque devolve o que mudou na tela.
- **Ouça:** [leia o que VoiceOver e TalkBack falam](#leia-o-que-voiceover-e-talkback-falam), em texto.
- **Teste:** [salve um fluxo em um arquivo curto](#a-ia-escreve-o-teste-você-roda-sem-ia) e rode de novo sem nenhuma IA.
- **Simule:** localização e trajetos por ruas de verdade, câmera, microfone, sinal ruim, permissões, idioma, tamanho do texto e deep links.
- **Grave:** capturas de tela e vídeos na moldura do aparelho, com o que o leitor de tela falou como legenda.
- **Compartilhe:** seu agente tem os mesmos controles que você, e o Trail mostra quando ele está usando o aparelho.
- **Saia da mesa:** o Trail Mobile mostra os aparelhos do seu Mac no iPhone ou no iPad, pela sua própria rede. [Entre no beta pelo TestFlight](https://testflight.apple.com/join/d6vz8WXF).

## O que funciona em cada aparelho

Simuladores e emuladores cobrem todas as linhas, com os limites das notas. Celulares de verdade cobrem quase todas.

| | Simulador iOS | iPhone e iPad | Emulador Android | Celular Android |
| --- | :---: | :---: | :---: | :---: |
| Ver a tela e usar | ✅ | ✅ | ✅ | ✅ |
| Capturas de tela e vídeos | ✅ | ✅ | ✅ | ✅ |
| Testes salvos | ✅ | ✅ | ✅ | ✅ |
| Elementos | ✅ | ✅ | ✅ | ✅ |
| Logs, crashes e desempenho | ✅ | ✅ | ✅ | ✅ |
| O que o leitor de tela fala | ✅ | ✅ | ✅ | ✅ |
| Chamadas de rede | ✅ | 🟡 ¹ | ✅ ² | 🟡 ¹ |
| Dados salvos pelo app | ✅ | – | ✅ ³ | ✅ ³ |
| Localização, deep links e tamanho do texto | ✅ | ✅ | ✅ | ✅ |
| Idioma | ✅ | ✅ | ✅ | ✅ |
| Permissões | ✅ | – | ✅ | ✅ |
| Face ID e impressão digital | ✅ | – | ✅ | – |
| Câmera e microfone simulados | ✅ | – | ✅ | – |
| Conexão lenta ou sem conexão | ✅ | – | ✅ | – |

¹ Em parte: builds de debug do React Native conectados ao Metro. [Builds de debug nativos estão planejados](https://github.com/ailtonvivaz/trail/issues/110). ² HTTPS exige uma imagem do sistema sem Google Play. ³ Builds depuráveis.

## Leia o que VoiceOver e TalkBack falam

O Trail liga o leitor de tela e anota cada palavra que ele fala. Este coração parece certo em uma captura de tela. O VoiceOver só diz “Botão”.

<table align="center">
  <tr><th width="50%">VoiceOver</th><th width="50%">TalkBack</th></tr>
  <tr><td colspan="2" align="center"><img src="docs/assets/pt/readers.webp" alt="A mesma tela em um iPhone e em um Pixel. O foco do leitor de tela está em um botão de coração no canto de cima." width="560"></td></tr>
  <tr><td align="center">Menu, botão Voltar</td><td align="center">Navegar para cima, botão</td></tr>
  <tr><td align="center"><b>Botão</b></td><td align="center"><b>Sem rótulo, botão</b></td></tr>
  <tr><td align="center">Flat White</td><td align="center">Flat White</td></tr>
</table>

## A IA escreve o teste. Você roda sem IA.

Seu agente salva os passos e as conferências em um arquivo curto, fácil de ler. Rode pelo app ou pelo terminal quantas vezes quiser. Se uma conferência falha, o comando também falha.

```yaml
name: Dois Flat Whites
app: com.trail.demo.bean
steps:
  - launch_app
  - tap: { query: { accessibilityIdentifier: drink-flat-white } }
  - tap: { query: { accessibilityIdentifier: add-to-cart } }
  - tap: { query: { accessibilityIdentifier: add-to-cart } }
  - tap: { query: { label: Sacola, role: tab } }
  - assert_element: { query: { label: "Total, R$ 36,00" }, until: appears }
```

```sh
trail scenario run dois-flat-whites.trail
```

## Conecte um agente

Na primeira vez que você abre o Trail Desktop, ele oferece conectar o Claude Code ou o Codex. Para fazer isso pelo terminal:

```sh
trail integrations connect claude-code        # ou codex
trail integrations install-skill claude-code
```

Em qualquer outro cliente MCP, registre `trail mcp` como servidor stdio local. As [skills do Trail](skills/) ensinam o agente a usar um aparelho; para [atualizar ou remover](docs/command-line.md#agent-skills) (em inglês), basta um comando.

Depois, peça algo que dê para acompanhar:

> Coloque duas bebidas na sacola no simulador de iPhone, confira o total e me mostre as chamadas de rede.

> Ligue o VoiceOver e me diga quais botões desta tela não têm nome.

> Salve o que você acabou de fazer como um cenário do Trail, para eu rodar de novo.

[![Servidor MCP do Trail no Glama](https://glama.ai/mcp/servers/ailtonvivaz/trail/badges/score.svg)](https://glama.ai/mcp/servers/ailtonvivaz/trail)

## Use a linha de comando

```sh
trail devices list
trail app launch com.example.app
trail snapshot
trail tap "Entrar" --completion change
trail wait element appears "Boas-vindas"
trail screen image tela.png
```

Com um só aparelho ligado, não precisa dizer qual. Com vários, ou em um script, veja [como escolher o aparelho e o app](docs/command-line.md) (em inglês). Rode `trail --help` ou `trail <comando> --help` para ver o resto, e `trail guide` para ler os guias que seu agente lê.

## Requisitos

- Linux x86_64 ou Windows x64 para o comando `trail` e o servidor MCP. O `trail doctor` diz o que falta.
- O Trail Desktop exige um Mac com Apple silicon e macOS 26.3 ou mais novo.
- Xcode para usar simuladores iOS; Android SDK para emuladores e celulares Android.
- Trail Mobile: iOS ou iPadOS 26 ou mais novo.
- iPhone e iPad físicos: iOS 17 ou mais novo (testado no iOS 26 e 27). Wi-Fi depois de parear com um cabo foi validado no iOS 27.
- Android físico: Android 8.0 (API 26) ou mais novo, por USB ou depuração sem fio.
- O controle completo do VoiceOver em aparelhos Apple físicos exige iOS 27 ou mais novo.
- Instala arquivos `.app`, `.ipa` e `.apk`. Android App Bundles (`.aab`) não são aceitos.

O Homebrew confere só a versão principal do macOS: ele pode instalar o Trail no 26.0–26.2, mas o app exige **macOS 26.3 ou mais novo**.

## Compile o código

Você precisa do Xcode 27 (SDK do macOS 27), do [Rust](https://rustup.rs) e do [XcodeGen](https://github.com/yonaskolb/XcodeGen). O app roda no macOS 26.3 ou mais novo.

```sh
scripts/build-rust.sh                          # trail e traild, em rust/target/debug
Apps/TrailDesktop/Scripts/generate-project.sh  # e abra Apps/TrailDesktop/TrailDesktop.xcodeproj
Apps/TrailMobile/Scripts/generate-project.sh
```

O repositório não traz nenhum time da Apple. Builds de Debug para Mac e para o Simulador do iOS funcionam como estão; para rodar em um iPhone físico, use o seu próprio time. Veja [Apps/Signing.xcconfig](Apps/Signing.xcconfig).

## Privacidade

O Trail não pede conta e não tem analytics no app. O Trail Desktop procura atualizações no GitHub pelo Sparkle.

## Estado do projeto

O Trail está na versão 0.x e muda rápido. Nomes de comandos, ferramentas MCP, contratos de protocolo e formatos de arquivo podem mudar entre versões; toda mudança desse tipo aparece em "Breaking changes" nas notas da versão. Já dá para usar hoje para controlar simuladores, emuladores e celulares com agentes e scripts. Se você automatiza com ele, fixe uma versão.

## Contribua

- Recomendamos trabalhar com um agente de código: o [AGENTS.md](AGENTS.md) e as skills em `.claude/skills` guiam o agente.
- Relatos de bug e pull requests com correções são bem-vindos, com um teste que falha antes da correção e passa depois.
- Para um recurso novo, abra uma proposta antes; depois de aceita, qualquer pessoa pode enviar o pull request.
- Traduções, inclusive para outros idiomas, são bem-vindas por pull request.
- Leia o [CONTRIBUTING.md](CONTRIBUTING.md) antes de abrir um pull request.

## Licença

O Trail usa a Apache License 2.0. Veja [LICENSE](LICENSE).
