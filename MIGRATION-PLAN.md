# Plano de migração: Tavo de Swift/SwiftUI para Go + MyGo (webview)

Status: aprovado pelo dono em 2026-12-07 (decisões na seção 11).
Documento de trabalho em português; quando a migração terminar, vira um ADR em inglês (0010) e este arquivo sai do repositório.

## 1. Objetivo e escopo

- Um código só para macOS, Windows e Linux: backend em Go e interface em HTML/TS dentro do webview do sistema, usando o MyGo.
- Rodar igual em versões diferentes do macOS (a máquina da empresa tem o 15.7.4; o app Swift foi feito e testado só no 26) e em versões mais antigas. Hoje o app exige macOS 15 e Swift 6.2; o MyGo declara macOS 12, mas o binário do Go 1.27 exige **macOS 13 Ventura** (medido na fase 0).
- **Paridade total de funcionalidades** com o que existe hoje (lista na seção 9). A interface pode ser simples, mas cada funcionalidade tem que funcionar de ponta a ponta.
- **Mesmo formato em disco.** As coleções, `local.json`, `session.json` e o Journal continuam compatíveis byte a byte. Quem já usa o Tavo abre as mesmas pastas sem conversão e sem diff no Git.
- Fora do escopo: as funcionalidades do PRD que ainda não existem em Swift (GraphQL, WebSocket, SSE, gRPC, scripts, runner, histórico, auth além de inherit/none). Elas entram depois, já em Go.

## 2. O que muda nas regras do projeto (decisão do dono)

`AGENTS.md` e `CLAUDE.md` hoje proíbem shell web ("No Electron, Tauri or web-based application shell") e exigem SwiftUI, URLSession e Keychain. A migração revoga isso. Na fase 0:

- reescrever `AGENTS.md` e `CLAUDE.md` para Go/TS: mesmas regras de produto (local-first, sem telemetria, sem vazar segredo, nunca sobrescrever mudança externa) e regras de engenharia em Go;
- ADR 0010 "Go + MyGo como plataforma", que substitui a ADR 0001 e a decisão "URLSession é o único motor" da ADR 0003;
- remover as skills `swift-*` / `swiftui-*` de `.claude/skills` no fim da migração.

## 3. Stack escolhida

| Camada | Escolha | Por quê |
|---|---|---|
| Linguagem do backend | Go 1.27.4, via diretiva `toolchain` no `go.mod` (o Go 1.27.0 instalado baixa a versão certa sozinho, sem instalação global) | O MyGo pede 1.27.3+ |
| Shell desktop | MyGo `v1.0.0-beta.6`, versão exata fixada | Webview nativo (WKWebView, WebView2, WebKitGTK 6), sem cgo, bindings tipados |
| Frontend | TypeScript + Vite (template padrão do MyGo) + **React 19** (escolha do dono) | Estado compartilhado (barra lateral, abas, modais) em poucos stores Zustand: um store pequeno por assunto, sem Redux nem Context aninhado |
| Editor de código | CodeMirror 6, com um componente React próprio e fino (sem wrapper de terceiros) | Substitui `CodeEditing`, `CodeSurface`, `TemplateTextView` e `LineNumberRuler`: realce de JSON, pares automáticos, colchete correspondente, números de linha, decorações `{{var}}`, autocompletar `{{` |
| CSS | CSS puro com variáveis em OKLCH (claro/escuro via `prefers-color-scheme`) | Visual web próprio (decisão de 2026-12-08); sem Tailwind |
| CLI | Pacote `flag` da biblioteca padrão, com subcomandos | Três comandos (`send`, `import`, `export`); não justifica o Cobra |
| YAML | `go.yaml.in/yaml/v3` (continuação oficial do yaml.v3), via API de `Node` | Recusamos anchors/aliases/tags e aplicamos limites de profundidade em cima do `Node`. Substitui o leitor YAML feito à mão. Confirmar licença e manutenção antes de fixar a versão |
| Syscalls | `golang.org/x/sys` | Rename exclusivo (`renamex_np`/`renameat2`) e `O_NOFOLLOW` |
| Segredos | `mygo.Secrets` (chaveiro do sistema) | Multiplataforma. **Risco:** limite de 2560 bytes por valor e nome de serviço/conta ainda a confirmar (seção 10) |
| Watcher | `mygo.WatchFiles` | Substitui o FSEvents |
| Lixeira, diálogos, área de transferência | `mygo.Shell.TrashItem`, `mygo.Dialog`, `mygo.Clipboard` | Nativos em cada sistema |

Testes: `testing` da biblioteca padrão em Go (table-driven, `httptest` no lugar do `CaptureServer`). Vitest só para lógica pura do frontend. Sem framework de mocks.

## 4. Arquitetura

As fronteiras continuam as de hoje: o núcleo não conhece interface, e a CLI e o app usam o mesmo núcleo.

```
Frontend (React, webview)         estado de interface: janelas, abas, rascunhos, seleção, modais
      │  cliente TS gerado por `mygo generate` (tipos vêm das structs Go, sem duplicar)
      ▼
internal/desktop                  único pacote que importa o MyGo: serviços com bind, eventos, diálogos
      │
      ▼
internal/workspace                 orquestração que hoje está em AppModel+*.swift e que não é interface:
      │                            coleções abertas, ambiente ativo, envio com snapshot congelado,
      │                            marcar segredo com rollback no chaveiro, Store as Secrets, sessão
      ▼
núcleo: model, jsonfile, storage, variables, transport, interchange, secrets   (sem MyGo, sem interface)
      ▲
cmd/tavo (CLI) ───────────────────┘
```

Quem é dono de quê:
- **Go é a fonte da verdade** de tudo que toca disco, rede ou chaveiro: arquivos da coleção, fingerprints, Journal, `local.json`, `session.json` (Go remove as credenciais antes de gravar), segredos, execuções.
- **O frontend guarda o estado de interface** (abas, aba de preview, rascunho e o fingerprint base de cada rascunho). Ele manda salvar com `basedOn` e recebe eventos de mudança externa para reconciliar (banners de conflito).
- Uma regra de segurança nunca fica só no frontend. Por exemplo, recusar credencial ao salvar, redação e bloqueio de envio com variável não resolvida são aplicados em Go.

### 4.1 Estrutura de pastas

Segue o layout comum na comunidade Go (`cmd/`, `internal/`, `testdata/`) e o template do MyGo (`main.go`, `mygo.config.ts` e o frontend na raiz). Não usa `pkg/`, porque ninguém de fora importa esse código.

```
tavo/
  main.go                     # app desktop: monta workspace, faz o bind dos serviços, menus, janela
  mygo.config.ts              # nome, identificador, versão, macos.minimumSystemVersion, linux.formats
  go.mod / go.sum
  package.json / bun.lock / vite.config.ts / tsconfig.json / index.html
  resources/icon.png          # gerado do SVG atual de docs/design/brand
  cmd/tavo/                   # CLI: main.go, send.go, import.go, export.go
  internal/
    model/                    # documentos, HTTPRequest, KeyValue, Body/Auth (uniões com "type"), VariableBinding, regras de nome sensível
    jsonfile/                 # escritor com os bytes do JSONEncoder do Swift, leitor estrito, detecção de chave desconhecida
    storage/                  # Store (1 por coleção), operações, Journal, nomes de arquivo, watcher, rename exclusivo por SO, localstate
    secrets/                  # interface Store pequena + implementação no chaveiro + implementação em memória para testes
    variables/                # template, escopos, resolução, redação, importação de variáveis (.env/JSON)
    transport/                # montagem da requisição, executor (net/http), timeline (httptrace), JSON formatter, snippets cURL/HTTPie
    interchange/              # import e export: um arquivo por formato (postman.go, bruno.go, insomnia.go, openapi.go, har.go, curl.go, tavo.go), mais findings, privacy, publish
    workspace/                # orquestração do app, testável sem UI (substitui a parte não visual do AppModel)
    desktop/                  # adaptadores MyGo: serviços com bind, eventos, diálogos, área de transferência
    testsupport/              # servidor de captura, diretórios temporários, identidade TLS sintética
  testdata/                   # fixtures movidas de TavoTestSupport/Resources (import/, tls/)
  src/                        # frontend
    main.tsx / App.tsx / style.css / mygo.ts (gerado, não editar)
    lib/stores/               # workspace.ts, tabs.ts, session.ts (Zustand)
    lib/components/           # Sidebar, TabBar, RequestBar, KeyValueTable, BodyEditor, ResponsePane, VariablesManager, ImportDialog, ExportDialog, SnippetDialog, Banner, Modal
    lib/editor/               # extensões do CodeMirror: json, template {{var}}, autocompletar
    lib/url.ts                # URL ⇄ linhas de query (porte de RequestEditor.setDisplayURL), com teste Vitest
  scripts/interop/            # scripts do leitor do Bruno (já existem)
```

Regras contra abstração demais:
- Nada de "service/repository" genérico. `storage.Store` é uma struct concreta, como o actor de hoje.
- Interfaces existem em só dois pontos: `secrets.Store`, que dá o chaveiro em memória nos testes e é o mesmo papel dos "4 closures" de hoje, e o rename exclusivo por sistema operacional (arquivos `rename_darwin.go`, `rename_linux.go` e `rename_windows.go` com build tags, sem interface).
- `interchange` começa como um pacote só. Só divide se passar de uns ~6 mil linhas ou se import e export pararem de compartilhar código.
- O MyGo fica preso em `main.go` + `internal/desktop`. Ele está em beta, e se precisarmos trocar de shell (por exemplo, Wails v3), o resto não muda.

### 4.2 Superfície de bindings (rascunho)

Poucos serviços, agrupados por assunto, não um por arquivo Swift:

- `Workspace`: `State()`, `OpenCollection()` (abre o diálogo em Go), `CreateCollection`, `RemoveCollection`, `Relink`/`OpenAsCopy`, `CreateRequest`, `CreateFolder`, `Rename`, `Duplicate`, `Move`, `Trash`, `SaveRequest(doc, basedOn, credentialChoice)`, ambientes (`Create`, `Rename`, `Duplicate`, `Reorder`, `Delete`, `SetActive`, `SetConfirmBeforeSending`), variáveis (`SaveScope`, `MarkSecret`, `MakePlain`, `Reveal`, `SetOverride`), globais.
- `Requests`: `Send(ctx, draft)`, onde cancelar = abortar o `AbortSignal`, e o `ctx` do MyGo cancela o `net/http`. Também `Preview(draft)` (referências e problemas para sublinhado e popover), `Snippet(draft, format, includeSecrets)` e `ParseCurl(text)` (colar curl na URL).
- `Interchange`: `PlanImport(source)`, `CommitImport(planID, options)`, `PlanExport(selection, format)`, `PublishExport(planID, path, options)`.
- `Session`: `Load()` e `Save(session)`, com debounce de ~1 s no frontend e gravação final ao sair.
- Eventos: `collectionChanged` (snapshot novo e issues), `collectionsChanged` (lista na barra lateral) e `menuCommand` (itens de menu nativos → ações do frontend).

Os tipos vêm das structs Go via `mygo generate`, então não existe "modelo duplicado" em TS. As uniões (`body`, `auth`, `value`) usam o mesmo formato `{"type": …}` do disco.

## 5. De → para (Swift → Go)

| Swift hoje | Go/TS depois | Atenção |
|---|---|---|
| `Model/*.swift` | `internal/model` | `Codable` com padrões → `UnmarshalJSON` que preenche os padrões; uniões com `MarshalJSON` manual |
| `JSONEncoder` (`prettyPrinted`, `sortedKeys`, `withoutEscapingSlashes`) | `internal/jsonfile.Write` | **Bytes idênticos:** `" : "` como separador, indentação de 2, array vazio como `[\n\n  ]`, UUID maiúsculo, `/` sem escape, sem escape de HTML (`<>&`), LF no final. Os testes golden atuais são portados literalmente e também comparados com arquivos gravados pelo app Swift |
| Leitura de chave desconhecida (`JSONSerialization`) | Decodificar em `map[string]any` e comparar conjuntos de chaves | O mesmo comportamento: só leitura e não pode enviar |
| `CollectionStore` (actor) | `storage.Store` com `sync.Mutex` | Fingerprint SHA-256, gravação em arquivo temporário + rename, permissões 0600 (no Windows as permissões POSIX não se aplicam: documentar) |
| `CollectionOperations` + `Journal` | `storage` | Mesma matriz de crash. Rename exclusivo: macOS `unix.RenamexNp(RENAME_EXCL)`, Linux `unix.Renameat2(RENAME_NOREPLACE)`, Windows `MoveFileEx` sem `REPLACE_EXISTING` |
| `DirectoryWatcher` (FSEvents) | `mygo.WatchFiles` ou `fsnotify`, com debounce de 300 ms | O watcher fica atrás de uma função em `storage`. Testar o caso "a pasta raiz foi movida" em cada sistema |
| `LocalState` (Application Support) | `os.UserConfigDir()/Tavo` | No macOS é o mesmo `~/Library/Application Support/Tavo`. O campo `bookmark` é preservado e ignorado (o app não é sandbox), e o `path` passa a ser usado |
| `SecretStore` (Keychain) | `secrets.Store` sobre `mygo.Secrets` | Contas `<localID>/<bindingID>` e `global/<bindingID>` mantidas |
| `HTTPExecutor` (URLSession) | `transport` com `net/http` (um `Transport` por execução, sem cache, sem cookie jar) | Várias gambiarras do URLSession somem (seção 6) |
| Métricas do URLSession | `net/http/httptrace` | DNS, conexão, TLS, primeiro byte, redirecionamentos na timeline |
| `Variables/*` | `internal/variables` | Porte direto: gramática, limites, ciclo, redação em todas as codificações |
| `Import/*`, `Export/*` | `internal/interchange` | Limites (64 MiB, 20k entradas, 32 níveis, 128 de aninhamento), `O_NOFOLLOW` (no Windows: `Lstat` + recusar reparse points) |
| `TavoCLI` (ArgumentParser) | `cmd/tavo` (`flag`) | Mesmos flags e mesmos exit codes 0/1/2/3/130; os testes de CLI rodam o binário compilado |
| `AppModel+*.swift` | `internal/workspace` (regra) + stores Zustand (estado da interface) | Os testes de workflow do app (`AppTests`) viram testes Go em `workspace` |
| Views SwiftUI/AppKit | Componentes React | Interface básica, com todas as funções |
| Menus `CommandGroup` | `mygo.NewMenu` + atalhos `CmdOrCtrl+…` | Cada item emite `menuCommand` para a janela com foco |
| Tags do Finder na criação da coleção | Removidas (decisão do dono) | |
| `NSAllowsArbitraryLoads` (ATS) | Não precisa | Go não tem ATS |

## 6. Comportamento HTTP: o que muda com `net/http`

A ADR 0003 documenta limitações do URLSession. Com `net/http`:

- **Melhora:**
  - corpo em GET/HEAD passa a ser enviado, com um aviso não bloqueante (decisão do dono);
  - cabeçalhos repetidos vão como linhas separadas;
  - sem `Accept-Language` com o idioma do sistema;
  - 401 com Basic/Digest volta com corpo e sem reenvio automático;
  - dá para forçar HTTP/1.1.
- **Precisa de código:** a política de redirecionamento (`CheckRedirect`): no máximo 10, restaurar cabeçalhos sensíveis na mesma origem, remover e registrar em origem diferente. Timeouts de 30 s ocioso e 60 s total, limite de 32 MiB com `truncated`, `User-Agent: Tavo/<versão>`. Descompressão: o Go só descomprime sozinho quando ele mesmo pediu gzip. Fazer igual ao Swift (tamanho "decoded" e tamanho no fio separados).
- **Piora:** o `net/http` escreve os cabeçalhos em ordem alfabética, sem a ordem do usuário. Documentar.
- **Risco corporativo:** proxy. O URLSession usa o proxy do sistema (inclusive PAC). O Go só lê `HTTP_PROXY`/`HTTPS_PROXY`. Numa empresa com proxy obrigatório, as requisições podem falhar. Proposta: suportar variáveis de ambiente + um campo de proxy nas configurações, e medir na máquina da empresa na fase 0. CA corporativa: no macOS e no Windows o Go verifica TLS pelo sistema, então uma CA instalada pela empresa é aceita.
- Os 28 testes do `HTTPExecutorTests` são portados, e as expectativas que eram "limitação do URLSession" passam a refletir o novo comportamento. Cada mudança de contrato fica listada na ADR 0010.

## 7. Fases

Cada fase termina com build e testes passando, e o progresso registrado em `docs/engineering/progress.md` com os comandos reais. O Swift continua no repositório, intacto e funcionando, até a fase 6. O trabalho é feito numa branch `go-migration`.

### Fase 0: validação na máquina da empresa (primeiro, porque é o maior risco)
1. Atualizar o Go para 1.27.3+ (com sua autorização, porque é instalação global). Rodar `bunx mygo-cli init` num diretório de rascunho e `mygo doctor`.
2. Um app de teste mínimo com: janela, um binding, um evento, `Dialog.Open`, `Secrets` (gravar/ler/apagar), `WatchFiles`, `Clipboard` e uma requisição HTTPS digitada por você no Mac da empresa para uma API que você já usa lá (via proxy, se houver). Esse teste é manual: nenhum endpoint ou credencial da empresa entra em fixture, log ou prompt.
3. `mygo build -platform darwin/universal`, que serve tanto para Mac Intel quanto Apple Silicon. Levar o `.app` para o Mac da empresa (sem assinatura: `xattr -dr com.apple.quarantine` ou abrir pelo Finder com clique direito → Abrir) e testar tudo.
4. Confirmar se o `mygo.Secrets` lê os itens já gravados pelo Tavo Swift (serviço `Tavo`). Se não ler, planejar a migração única dos segredos (seção 10).
5. Reescrever `AGENTS.md`/`CLAUDE.md` e escrever o rascunho da ADR 0010.

**Critério de saída:** o app de teste funciona no Mac da empresa. Se não funcionar, paramos e reavaliamos antes de portar qualquer coisa.

### Fase 1: núcleo de dados
`model`, `jsonfile`, `storage` (store, operações, Journal, recuperação, watcher, localstate), `secrets`.
Testes portados: `CollectionStoreTests`, `CollectionOperationsTests`, `EnvironmentStorageTests`, `LocalStateTests`, `KeychainIntegrationTests` (opt-in). Teste extra: abrir uma cópia de uma coleção real criada pelo app Swift, salvar sem mudanças e confirmar que **não muda nenhum byte**.

### Fase 2: variáveis, HTTP e `tavo send`
`variables`, `transport`, `cmd/tavo send`.
Testes: `VariableResolutionTests`, `RequestResolutionTests`, `HTTPExecutorTests`, `JSONFormatterTests`, `RequestSnippetTests` (o snippet curl roda em `/bin/sh` contra o servidor de captura), `SendCommandTests`.

### Fase 3: import/export e `tavo import|export`
`interchange` e os comandos da CLI.
Testes: `ImportFormatTests`, `ImportBehaviorTests`, `NativeExportTests`, `ForeignExportTests`, `CurlExportTests`, `ExportPrivacyTests`, `ExportPublisherTests`, `ImportCommandTests`, `ExportCommandTests`, e o round trip com o leitor real do Bruno (`scripts/interop`). Fixtures reaproveitadas sem mudança.

### Fase 4: workspace (regras do app sem interface)
Ambiente ativo por coleção, envio com snapshot congelado (valores dinâmicos únicos por envio), bloqueio por variável não resolvida, confirmação antes de enviar, marcar segredo e tornar plano (ordem chaveiro/arquivo e rollback), Store as Secrets, reconciliação com mudança externa, sessão sem credenciais, relink e cópia separada, apagar coleção cancela requisição em andamento.
Testes: o equivalente em Go de `WorkflowTests`, `VariableWorkflowTests`, `ExternalChangeTests`, `SessionTests`, `ReferenceEditingTests`, `ImportWorkflowTests` e `ExportWorkflowTests`.

### Fase 5: app desktop com interface básica
`main.go` + `internal/desktop` + frontend. Ordem das partes verticais:
1. Barra lateral (coleções, pastas, requisições, rascunhos) + abas (preview, fixar, fechar, reabrir, próxima/anterior) + editor de requisição + enviar/cancelar + resposta.
2. Salvar, credenciais, conflitos e banners de mudança externa, sessão restaurada ao abrir.
3. Gerenciador de ambientes e variáveis + seletor de ambiente na barra + popover da referência + autocompletar `{{`.
4. Operações na árvore (novo, renomear, duplicar, mover com arrastar, lixeira, criar coleção com pasta padrão).
5. Importar (arquivo, pasta, área de transferência, colar curl na URL), exportar, copiar como comando.
6. Menus nativos e atalhos, múltiplas janelas.

Verificação: `mygo dev` + roteiro manual da seção 9 em cada parte, e a interface conferida no navegador com DevTools (`mygo dev -web`) para screenshots. Vitest para `url.ts` e para a lógica de reconciliação de abas.

### Fase 6: multiplataforma, empacotamento e limpeza
- `mygo build -platform darwin/universal,windows/amd64,linux/amd64`. Testar Windows e Linux numa VM (WebView2; WebKitGTK 6 exige Ubuntu 24.04+ ou equivalente).
- Ícone a partir do SVG da marca.
- Atualizar `README.md` (instalação nova) e o `Makefile` (`make dev`, `make test`, `make build`, `make cli`).
- Remover `App/`, `AppTests/`, `TavoKit/`, `Tavo.xcodeproj/`, `build/`, `scripts/dev.sh` e `scripts/make-icon.swift`. O histórico fica no Git.
- Promover este plano à ADR 0010, atualizar `architecture.md`, `data-model.md`, `testing.md` e `distribution.md`.

## 8. Estratégia de testes

- **Os testes são o contrato.** Cada teste Swift que protege um comportamento ganha um equivalente em Go antes da implementação correspondente estar "pronta". Os testes que só existiam por causa do AppKit (por exemplo, `BodyEditorTypingTests` e as teclas mortas do layout brasileiro) viram verificação manual no CodeMirror, que já trata IME e composição.
- As verificações de mutação registradas no `progress.md` são repetidas nos pontos críticos: fingerprint, redação, rollback do chaveiro, credenciais na sessão e undo do Journal.
- Testes com timeout explícito (`-timeout`) e servidor `httptest` local. Isso resolve o travamento intermitente que acontecia no `make test` do Swift.
- O comando de verificação de cada fase é `go vet ./... && go test ./...`, mais `bun run build` e `vitest` a partir da fase 5.

## 9. Checklist de paridade (o que precisa funcionar ao final)

**Coleções e árvore**
- [ ] Criar coleção: pasta padrão `Documents/Tavo/Collections`, validação do nome, pasta avançada.
- [ ] Abrir, remover da barra lateral, relink de pasta movida, abrir como cópia separada.
- [ ] Pastas e requisições: criar, renomear, duplicar, mover e reordenar arrastando (com Journal), mandar para a Lixeira com confirmação.
- [ ] Arquivos ilegíveis, desconhecidos ou de versão futura: reportados e só leitura, nunca regravados.
- [ ] Mudança externa (Git, outro editor): editor limpo recarrega; editor com rascunho mostra banner com Discard/Save as Copy/Keep Mine; arquivo apagado mantém a aba.

**Rascunhos, abas e janelas**
- [ ] Requisição rascunho: criar, apagar com confirmação, usar as variáveis de uma coleção aberta.
- [ ] Abas: aba de preview, fixar, ponto de "editado", fechar, reabrir fechada, próxima/anterior.
- [ ] Várias janelas.
- [ ] Sessão restaurada ao abrir (rascunhos incluídos, sem credenciais digitadas, nada enviado).

**Editor de requisição e envio**
- [ ] Método, incluindo métodos personalizados.
- [ ] URL sincronizada com as linhas de params.
- [ ] Colar comando curl na URL preenche a requisição (Undo volta).
- [ ] Params e headers: linha em branco no fim, ativar/desativar, reordenar, contadores; valores de cabeçalho sensível mascarados até revelar.
- [ ] Body none/text com content type: realce de JSON, pares automáticos, colchete correspondente, números de linha, aviso (não bloqueante) de GET/HEAD com corpo.
- [ ] `{{var}}`: realce, sublinhado se não resolvida, tooltip, autocompletar ao digitar `{{`, popover com edição no lugar certo, Create Variable from Selection.
- [ ] Enviar (⌘↩) e cancelar (⌘.).
- [ ] Banner bloqueando o envio se houver problema de variável; confirmação de ambiente marcado (produção).
- [ ] Resposta antiga marcada como desatualizada; resposta truncada a partir de 32 MiB.

**Resposta**
- [ ] Badge de status, duração, tamanho (decodificado e no fio), protocolo, ambiente.
- [ ] Body Pretty/Raw, quebra de linha, copiar.
- [ ] Headers; Timeline (redirecionamentos, métricas).

**Salvar**
- [ ] ⌘S.
- [ ] Prompt de credenciais (Store as Secrets padrão / texto / cancelar).
- [ ] Conflito com Replace / Save as Copy.

**Ambientes e variáveis**
- [ ] Modal com seletor de coleção, filtro, ambientes, Collection Variables e Global, com contagens.
- [ ] Criar, renomear, duplicar (com ou sem segredos), reordenar e apagar ambientes; Confirm before sending.
- [ ] Variáveis: editar, ativar/desativar, descrição, apagar com confirmação.
- [ ] Segredo no chaveiro (marcar, tornar texto, revelar) e override local deste computador.
- [ ] Pontos de uso ("valor enviado"); importar variáveis (.env/JSON); exportar ambiente(s).
- [ ] Ambiente ativo por coleção, compartilhado entre janelas.

**Interoperabilidade**
- [ ] Importar Tavo, Bruno (.bru e YAML), Postman v2.0/2.1 + ambientes/globais, Insomnia v4/v5, OpenAPI 3.0/3.1, Swagger 2.0, HAR, cURL, `.env`/JSON. De arquivo, pasta ou área de transferência. Modal com findings, escolha de credenciais e destino (coleção nova ou existente).
- [ ] Exportar coleção, pasta, requisição e ambientes para Tavo, Bruno, Postman, Insomnia e cURL. Findings, redact/accept, diálogo de salvar, Show in Finder/Explorer.
- [ ] Copy as Command: cURL e HTTPie, segredos como placeholder por padrão, opção de incluir valores.

**CLI**
- [ ] `tavo send`, `tavo import` e `tavo export` com os mesmos flags e exit codes.

**Menus e privacidade**
- [ ] Todos os atalhos atuais (⌘N, ⌘T, ⌥⌘N, ⇧⌘N, ⌘O, ⌘W, ⇧⌘W, ⇧⌘T, ⌘S, ⇧⌘E, ⇧⌘I, ⌥⇧⌘I, ⌥⌘0, ⇧⌘], ⇧⌘[, ⌘↩, ⌘., ⌥⌘C). No Windows e no Linux, Ctrl no lugar de ⌘.
- [ ] Privacidade: nenhum socket aberto com o app ocioso (`lsof`), sem telemetria. Confirmar que o MyGo não faz checagem de update sozinho: o updater fica desligado.

## 10. Riscos

| Risco | Mitigação |
|---|---|
| MyGo está em beta (`1.0.0-beta.6`) | Versão exata fixada; MyGo só em `main.go`, `internal/desktop`, `internal/secrets` e o `netproxy` do `internal/transport`; a fase 0 valida tudo que usamos antes de portar |
| Mac da empresa não roda o app (versão do macOS, chip Intel, política de TI bloqueando app sem assinatura) | Fase 0 é exatamente esse teste, com build `universal` |
| Proxy corporativo | Medir na fase 0; suporte a variáveis de ambiente + configuração manual de proxy |
| `mygo.Secrets` com limite de 2560 bytes e/ou sem acesso aos itens do Keychain do Swift | Valores maiores: erro claro (ou usar `go-keyring` direto, a decidir na fase 0). Itens antigos: se não forem legíveis, oferecer na primeira abertura "reinserir segredos" listando quais faltam (o resolvedor já reporta "secret not set on this Mac") |
| Diferença de bytes no JSON gerado (diff no Git) | Testes golden portados + teste de "abrir e salvar sem mudanças" em coleções reais |
| Lógica sutil do AppModel perdida na tradução | Portar os testes de workflow do app primeiro (fase 4) e só depois montar a interface |
| A CLI `tavo` liga o MyGo inteiro (17 pacotes, ~15 MB) porque `internal/secrets` usa `mygo.Secrets` | Funciona no macOS (Chaveiro lido fora do app). Testar `tavo send` com segredo no Windows e num Linux sem tela antes de distribuir a CLI; se falhar, trocar só o `secrets` da CLI por uma biblioteca de keyring |
| Interface web parecendo "site" | Decisão do dono (2026-12-08): a interface é web com visual próprio, limpo e igual nos três sistemas, sem imitar controles do macOS; mantém o layout do app Swift. Menus, diálogos, área de transferência e lixeira continuam nativos. Fontes do sistema e `user-select: none` fora dos campos |

## 11. Decisões do dono (2026-12-07)

1. **Mac da empresa:** M1 (Apple Silicon), **macOS 15.7.4 Sequoia**. O app Swift (mínimo 15.0) abria lá, mas com bugs de interface: o SwiftUI se comporta diferente no 15 e no 26, e o caminho do código anterior ao 26 nunca tinha sido executado. O build para a empresa é `darwin/arm64` com `macos.minimumSystemVersion` 13.0 (o mínimo real do Go 1.27). Ainda não se sabe se há proxy obrigatório nem se o TI bloqueia apps sem assinatura: isso é medido na fase 0.
2. **Frontend:** React.
3. **Go:** atualizar autorizado. Usamos a diretiva `toolchain go1.27.4` no `go.mod`, que baixa a versão sozinha, sem mexer em `/usr/local/go`.
4. **Corpo em GET/HEAD:** enviado, com um aviso não bloqueante.
5. **Tags do Finder:** removidas.
6. **Repositório:** branch `go-migration` neste repo, Swift removido só no fim.

## 12. Resultados da fase 0 (2026-12-07, nesta máquina: M2 Pro, macOS 26.5.2)

App de teste em `/private/tmp/…/scratchpad/spike/app`. O `.dmg` para a empresa está em `build/probe/tavo-spike-0.1.0-arm64.dmg`.

- **Ferramentas:** `mygo doctor` passou. O MyGo é a `1.0.0-beta.6`, e o `go.mod` com `go 1.27.3` baixou o toolchain sozinho; `/usr/local/go` (1.27.0) não foi alterado.
- **Build:** `mygo build -platform darwin/arm64` gera um `.app` de 11,2 MB e um `.dmg` de 3,4 MB, com assinatura ad-hoc. **O binário tem `minos 13.0`** (`otool -l`), mesmo com o `Info.plist` dizendo 12.0. O mínimo real é macOS 13, e o config agora diz 13.0.
- **Funcionou no app empacotado** (cliques pela API de acessibilidade, resultados gravados num log):
  - chaveiro: set, get e delete;
  - watcher: um evento `create` com caminho relativo;
  - Lixeira;
  - diálogos de abrir pasta, salvar e confirmação (Escape cancela; botão destrutivo);
  - área de transferência;
  - menu nativo com ⌘N, ⌘S, ⌘↩ e ⌘.
- **Privacidade:** `lsof` não mostra nenhum socket com o app ocioso.
- **Achados:**
  - um `<button>` com foco consome ⌘↩ antes do menu. Os atalhos também chegam à página como `keydown`, então o frontend trata atalhos **só** pelo evento `menuCommand` e não por `keydown`, para não executar duas vezes;
  - `mygo.Secrets.Service("Tavo")` lê itens gravados no formato do Swift (serviço `Tavo`, conta `<local>/<binding>`), e o `security` lê os itens gravados pelo Go;
  - **apagar um item criado por outro binário falha** (`OSStatus -25244`, dono da ACL). Na migração, tornar um segredo texto plano ou apagar um ambiente pode deixar o item antigo no Keychain. A mensagem já existente ("an unused item is left behind") cobre esse caso; documentar na ADR 0010.
- **Falta (só você pode fazer, no Mac da empresa):**
  - abrir o `.dmg`;
  - arrastar o app para Applications. Se o macOS bloquear: clique direito → Abrir, ou `xattr -dr com.apple.quarantine "/Applications/Tavo Spike.app"`;
  - clicar em todos os botões;
  - fazer um Fetch para uma API que você já usa lá e cancelar outro no meio;
  - testar as abas e digitar com acento na caixa de texto;
  - me mandar o conteúdo de `~/tavo-probe.log` (sem URLs internas, se preferir) e a versão exata do macOS (menu Apple → Sobre este Mac).
