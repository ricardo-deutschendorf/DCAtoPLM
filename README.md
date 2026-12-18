# DCAtoPLM

Importa documentos do vault local do SolidWorks PDM para o Siemens Teamcenter.

O projeto pesquisa PDFs e documentos Word/Excel no PDM, interpreta os metadados
do cartão de dados e do nome do arquivo, prepara o lote e cria ou reutiliza
objetos no Teamcenter.

> [!WARNING]
> A integração foi desenvolvida para o Teamcenter 2312 e depende do assembly
> externo `Importar GD.exe`, de tipos de objetos específicos e de configurações
> próprias de cada ambiente. Valide a integração antes de usar em produção.

---

## Navegação

- [Funcionalidades](#funcionalidades)
- [Categorias suportadas](#categorias-suportadas)
- [Estrutura do projeto](#estrutura-do-projeto)
- [Requisitos](#requisitos)
- [Configuração](#configuração)
- [Execução](#execução)
- [Pesquisa no PDM](#pesquisa-no-pdm)
- [Plano e relatório](#plano-e-relatório)
- [Fluxos do Teamcenter](#fluxos-do-teamcenter)
- [Folhas NDT](#folhas-ndt)
- [Documentos Word e Excel](#documentos-word-e-excel)
- [Segurança](#segurança)
- [Limitações e solução de problemas](#limitações-e-solução-de-problemas)

---

## Funcionalidades

- Pesquisa pela API do SolidWorks PDM.
- Pesquisa local alternativa com `-NoVaultApi`.
- Pesquisa parcial ou com curingas `*` e `?`.
- Várias pesquisas separadas por vírgula.
- Pesquisa direta ou com seleção por pastas.
- Seleção múltipla de resultados.
- Detecção de documentos duplicados no lote.
- Leitura de revisão, descrição, aprovador e data de aprovação nos cartões PDM.
- Criação de Items e revisões no Teamcenter.
- Recuperação de destinos existentes com `-RecoverExisting`.
- Importação de PDFs em revisões novas ou existentes.
- Importação exclusiva de `.TIF` de `Desenhos Originais` como Dataset type `TIF`.
- Importação de Word/Excel em novos Items.
- Importação de desenho `.SLDDRW` em Folhas NDT.
- Solicitação de workflow para documentos Aprovados ou Verificados.
- Ignorar documentos marcados como Obsoletos no PDM.
- Fluxo `Preview`, que não altera o Teamcenter.
- Fluxo `Details`, com informações técnicas adicionais.
- Exportação Excel de todos os resultados encontrados com `-ExportExcel`.
- Processamento individual do lote, permitindo continuar após uma falha.
- Log e relatório CSV por execução.
- Reprocessamento de falhas por `-RetryReport`.

---

## Categorias suportadas

| Categoria no vault | Tipo interno | Comportamento |
| --- | --- | --- |
| `Desenhos Originais` | `Original` | Cria Item e revisão; importa o PDF |
| `Desenhos Originais` em modo TIF | `Original` | Reutiliza Item/revisão quando existem; importa somente `.TIF` como Dataset type `TIF` |
| `FP - Ficha de Processo (PDF)` | `Processo` | Cria Item com sufixo `-FP` e revisão; importa o PDF |
| `Folhas NDT` | `NDT` | Cria Item com sufixo `-NDT`; associa PDF e `.SLDDRW` |
| `Normas Externas` | `NormaExterna` | Cria Item e revisão; importa o PDF |
| `FP - XXRE Dimensional` | `DatasetOnly` | Importa PDF na revisão existente do Processo com código `-FP` |
| `XXDA` | `XXDA` | Cria Item e revisão; importa Word/Excel |
| `XXRE` | `XXRE` | Cria Item e revisão; importa Word/Excel |

As categorias são definidas pelo caminho completo do arquivo dentro do vault.
Tipos e propriedades são configurados por variáveis de ambiente para os ambientes
`Teste` e `Processo`.

Em `FP - XXRE Dimensional`, a revisão também é lida do nome do arquivo entre
colchetes no final; a revisão do cartão PDM é ignorada. Se não houver uma
revisão válida no nome, o script solicitará a revisão do Item existente.

---

## Estrutura do projeto

```text
DCAtoPLM/
├── import_dcaPdfToTeamcenter.ps1
├── functions/
│   ├── shared_modules/
│   │   ├── output_functions.ps1
│   │   └── reporting_functions.ps1
│   ├── import_plan_modules/
│   ├── pdm_modules/
│   ├── search_modules/
│   └── teamcenter_modules/
├── start_DCAtoPLM.bat
├── start_details_DCAtoPLM.bat
├── start_export_excel_DCAtoPLM.bat
├── start_original_tif_DCAtoPLM.bat
├── example.env
└── README.md
```

| Arquivo ou pasta | Responsabilidade |
| --- | --- |
| `import_dcaPdfToTeamcenter.ps1` | Inicialização, pesquisa, preparação, orquestração e resumo |
| `functions/shared_modules/` | Funções compartilhadas de saída e relatórios |
| `functions/pdm_modules/` | Conexão ao PDM, cartões, arquivos e metadados |
| `functions/import_plan_modules/` | Preparação do plano, do PDF e dos documentos NDT |
| `functions/search_modules/` | Pesquisa por código e pasta |
| `functions/teamcenter_modules/` | Conexão, criação, consulta, Datasets e workflows |
| `start_DCAtoPLM.bat` | Inicializador recomendado no Windows |
| `start_details_DCAtoPLM.bat` | Inicializador com `-Details` |
| `start_export_excel_DCAtoPLM.bat` | Pesquisa todos os resultados e exporta os campos PDM para Excel |
| `start_original_tif_DCAtoPLM.bat` | Importa somente `.TIF` de Desenhos Originais como Dataset type `TIF` |
| `start_xxre_dimensional_DCAtoPLM.bat` | Pesquisa os códigos informados somente em `FP - XXRE Dimensional` |
| `start_recoverdata.bat` | Pesquisa itens e atualiza aprovador/data nos desenhos originais ELEB e HAMILTON |
| `example.env` | Modelo de configuração |

---

## Requisitos

- Windows.
- Windows PowerShell compatível com os scripts.
- Cliente SolidWorks PDM instalado.
- `Interop.EdmLib.dll`.
- Vault PDM configurado e acessível.
- Conta PDM com permissão para localizar e baixar os arquivos.
- Siemens Teamcenter 2312 ou assembly compatível.
- Assembly de integração `Importar GD.exe` instalado ou disponível em rede.
- Conta Teamcenter com permissões para criar Items, revisões e Datasets.
- Permissão para iniciar os workflows configurados.

Não são necessários privilégios de administrador durante a execução normal.

---

## Estrutura esperada do vault

A raiz é configurada por `DCA_ROOT`:

```text
C:\VAULT_ROOT\
└── Documentação\
    ├── Desenhos Originais\
    ├── FP - Ficha de Processo (PDF)\
    ├── FP - Ficha de Processo\
    │   └── <cliente>\
    │       ├── Folhas NDT\
    │       └── Folhas NDT PDF\
    ├── FP - XXRE Dimensional\
    ├── Normas Externas\
    ├── XXDA\
    └── XXRE\
```

Nomes e estruturas internas podem variar; revise as funções de classificação e
as pastas excluídas após migrar o projeto para outro vault.

---

## Configuração

### Arquivo `.env`

O método recomendado é copiar `example.env` para `.env` e ajustar todos os
valores locais:

```powershell
Copy-Item .\example.env .\.env
```

O arquivo `.env` é ignorado pelo Git e não deve ser enviado ao repositório.
Também pode conter caminhos internos, usuários e senhas.

Como alternativa, os arquivos `.bat` podem carregar `DCAtoPLM.local.bat` ao lado
do inicializador quando `.env` não existir.

### Vault e PDM

```ini
DCA_ROOT=C:\Cofre
DCA_VAULT_NAME=NomeDoVault
DCA_PDM_LIB=C:\Caminho\Interop.EdmLib.dll
DCA_VAULT_CREDENTIAL=
```

`DCA_VAULT_CREDENTIAL` pode apontar para um arquivo de credencial protegido
criado por `Export-Clixml`. Quando estiver vazio, o script tenta `LoginAuto`.

### Assembly e arquivos temporários

```ini
DCA_IMPORTER_SOURCE=\\servidor\pasta\ImportarGD
DCA_IMPORTER_DESTINATION=C:\Temp\DCAtoPLM\ImportarGD
DCA_IMPORTER_PATH=C:\Temp\DCAtoPLM\ImportarGD\Importar GD.exe
DCA_TEMP_FOLDER=C:\Temp\DCAtoPLM
DCA_RETRY_COUNT=2
DCA_RETRY_DELAY_SECONDS=2
```

Se o executável não existir no destino, o script copia automaticamente os
arquivos de `DCA_IMPORTER_SOURCE` para `DCA_IMPORTER_DESTINATION` ao conectar
ao Teamcenter.

`DCA_RETRY_COUNT` define quantas tentativas adicionais sao feitas apos uma
falha temporaria. `DCA_RETRY_DELAY_SECONDS` define a espera entre tentativas.

Os arquivos temporarios sao isolados por execucao em:

```text
DCA_TEMP_FOLDER\runs\<EXECUCAO>\
```

Logs e CSV continuam em `DCA_TEMP_FOLDER\logs` e
`DCA_TEMP_FOLDER\reports`.

Os PDFs, Word e Excel temporários são gravados em `DCA_TEMP_FOLDER`. O log e o
relatório da execução ficam nas subpastas `logs` e `reports`.

### Ambientes do Teamcenter

```ini
DCA_TC_ENV=Teste
DCA_BLOCK_APPROVER_IN_PROCESS=true

DCA_TC_TEST_URL=http://servidor-teste:8080/tc
DCA_TC_TEST_USER=usuario_teste
DCA_TC_TEST_PASSWORD=

DCA_TC_PROCESS_URL=http://servidor-processo:8080/tc
DCA_TC_PROCESS_USER=usuario_processo
DCA_TC_PROCESS_PASSWORD=
```

Ambientes válidos:

- `Teste`
- `Processo`

No ambiente `Processo`, `DCA_BLOCK_APPROVER_IN_PROCESS=true` impede a gravação
de aprovador e data de aprovação nesses campos PDM. Deixe a variável vazia ou
apague-a para permitir a gravação.

### Objetos de negócio

Configure um tipo de Item e um tipo de revisão para cada categoria suportada,
separadamente para `Teste` e `Processo`.

Exemplo:

```ini
DCA_TC_TEST_ORIGINAL_ITEM_TYPE=TIPO_ITEM_DESENHO
DCA_TC_TEST_ORIGINAL_REVISION_TYPE=TIPO_ITEM_DESENHORevision

DCA_TC_TEST_PROCESS_ITEM_TYPE=TIPO_ITEM_PROCESSO
DCA_TC_TEST_PROCESS_REVISION_TYPE=TIPO_ITEM_PROCESSORevision

DCA_TC_TEST_STANDARD_ITEM_TYPE=TIPO_ITEM_NORMA
DCA_TC_TEST_STANDARD_REVISION_TYPE=TIPO_ITEM_NORMARevision

DCA_TC_TEST_NDT_ITEM_TYPE=TIPO_ITEM_NDT
DCA_TC_TEST_NDT_REVISION_TYPE=TIPO_ITEM_NDTRevision

DCA_TC_TEST_XXDA_ITEM_TYPE=TIPO_ITEM_DOCUMENTO
DCA_TC_TEST_XXDA_REVISION_TYPE=TIPO_ITEM_DOCUMENTORevision

DCA_TC_TEST_XXRE_ITEM_TYPE=TIPO_ITEM_DOCUMENTO
DCA_TC_TEST_XXRE_REVISION_TYPE=TIPO_ITEM_DOCUMENTORevision
```

Repita a configuração no bloco `DCA_TC_PROCESS_*` para o ambiente de Processo.
Cada ambiente também pode configurar propriedades e valores de cliente.

Variáveis compartilhadas adicionais:

```ini
DCA_TC_DATASET_COMPANY=Empresa
DCA_TC_INTEGER_PROPERTIES=propriedade1;propriedade2
DCA_TC_APPROVED_WORKFLOW=NOME_DO_TEMPLATE
DCA_TC_OBSOLETE_WORKFLOW=NOME_DO_TEMPLATE_OBSOLETO
```

`DCA_TC_INTEGER_PROPERTIES` aceita nomes separados por ponto e vírgula, vírgula
ou barra vertical. Use vazio ou `none` quando nenhuma propriedade for inteira.

Para `NormaExterna`, a revisão do cartão PDM é usada tanto como revisão do
documento quanto como `item_revision_id` no Teamcenter.

### Variáveis dos cartões PDM

```ini
DCA_PDM_VAR_PROCESS_REVISION=Revision
DCA_PDM_VAR_PROCESS_DESCRIPTION=Descricao|Descricao2
DCA_PDM_VAR_PROCESS_APPROVER=Aprovador
DCA_PDM_VAR_PROCESS_APPROVAL_DATE=DataAprovacao

DCA_PDM_VAR_DATASET_REVISION=Revision
DCA_PDM_VAR_ORIGINAL_REVISION=Revision
DCA_PDM_VAR_ORIGINAL_DESCRIPTION=Descricao
DCA_PDM_VAR_STANDARD_REVISION=Revision|RevisaoDoc
DCA_PDM_VAR_STANDARD_DESCRIPTION=Descricao
DCA_PDM_VAR_NDT_APPROVER=Aprovador
DCA_PDM_VAR_NDT_APPROVAL_DATE=DataAprovacao
DCA_PDM_VAR_XXDA_REVISION=Revision
DCA_PDM_VAR_XXRE_REVISION=Revision
```

Vários nomes podem ser separados por `|` ou `;`. O script testa os nomes na
ordem configurada. O valor encontrado no cartão tem prioridade sobre o valor
extraído do nome do arquivo.

### Datasets

```ini
DCA_TC_NDT_DRAWING_DATASET_TYPE=TIPO_DATASET
DCA_TC_NDT_DRAWING_TOOL=Ferramenta
DCA_TC_NDT_DRAWING_REFERENCE=REFERENCIA

# Desenhos Originais TIF (Dataset type fixo: tif).
DCA_TC_ORIGINAL_TIF_TOOL=TIF_Tool
DCA_TC_ORIGINAL_TIF_REFERENCE=TIF_Reference

DCA_TC_WORD_DOC_DATASET_TYPE=MSWord
DCA_TC_WORD_DOC_TOOL=MSWord
DCA_TC_WORD_DOC_REFERENCE=word
DCA_TC_WORD_DOCX_DATASET_TYPE=MSWordX
DCA_TC_WORD_DOCX_TOOL=MSWord
DCA_TC_WORD_DOCX_REFERENCE=word

DCA_TC_EXCEL_XLS_DATASET_TYPE=MSExcel
DCA_TC_EXCEL_XLS_TOOL=Excel
DCA_TC_EXCEL_XLS_REFERENCE=excel
DCA_TC_EXCEL_XLSX_DATASET_TYPE=MSExcelX
DCA_TC_EXCEL_XLSX_TOOL=Excel
DCA_TC_EXCEL_XLSX_REFERENCE=excel
DCA_TC_EXCEL_XLSM_DATASET_TYPE=MSExcelM
DCA_TC_EXCEL_XLSM_TOOL=Excel
DCA_TC_EXCEL_XLSM_REFERENCE=excel
```

Para o Dataset type `TIF`, use ToolUsed `TIF_Tool` e named reference
`TIF_Reference`. O modo TIF interrompe a execução antes de qualquer criação se
essas configurações estiverem ausentes.

### Pastas excluídas

```ini
DCA_EXCLUDED_FOLDERS=PastaExcluida1|PastaExcluida2
```

Os nomes configurados são usados para ignorar documentos cujos caminhos
correspondam às pastas excluídas.

---

## Execução

### Inicializador recomendado

```text
start_DCAtoPLM.bat
```

### Modo Details

```text
start_details_DCAtoPLM.bat
```

### Exportar aprovadores do PDM para Excel

```text
start_export_excel_DCAtoPLM.bat
```

Informe a pesquisa do mesmo modo que no inicializador normal. O modo exporta
todos os resultados de cada código ou pasta pesquisada, sem pedir seleção de
itens e sem conectar ao Teamcenter. O arquivo `.xlsx` contém ID, Aprovador PDM
e Data aprovador PDM e é salvo em `DCA_TEMP_FOLDER\reports`.

Também pode ser iniciado diretamente:

```powershell
.\import_dcaPdfToTeamcenter.ps1 -ExportExcel -SourceCode "AMS 2248, AMS 2249"
```

### Importar desenhos originais TIF

```text
start_original_tif_DCAtoPLM.bat
```

O modo pesquisa exclusivamente arquivos `.TIF` dentro de `Desenhos Originais`.
Reutiliza a revisão do Item original quando localizada e cria Item/revisão se o
Item não existir. Se já houver um Dataset type `TIF` na revisão, ele é mantido e
a importação é ignorada; nenhum Dataset existente é substituído ou apagado.

### Execução direta

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\import_dcaPdfToTeamcenter.ps1
```

### Preview

```powershell
.\import_dcaPdfToTeamcenter.ps1 -SourceCode "AMS 2248" -Preview
```

Preview pesquisa e prepara o plano, mas não:

- conecta ao Teamcenter;
- cria ou altera Items e revisões;
- copia arquivos para o diretório de importação;
- importa Datasets;
- solicita workflows.

### Details

```powershell
.\import_dcaPdfToTeamcenter.ps1 `
  -SourceCode "AMS 2248" `
  -Preview `
  -Details `
  -OutputDelayMilliseconds 0
```

### Reprocessar falhas

```powershell
.\import_dcaPdfToTeamcenter.ps1 `
  -RetryReport "C:\Temp\DCAtoPLM\reports\DCAtoPLM_EXECUCAO.csv"
```

`-RetryReport` não pode ser usado com `-Preview` ou `-SourceCode`.

---

## Parâmetros

| Parâmetro | Padrão | Descrição |
| --- | --- | --- |
| `-SearchRoot` | `DCA_ROOT` | Raiz local do vault |
| `-SourceCode` | vazio | Pesquisa por código ou pasta |
| `-ItemName` | vazio | Nome inicial opcional do Item |
| `-VaultName` | `DCA_VAULT_NAME` | Nome do vault PDM |
| `-PdmLibraryPath` | `DCA_PDM_LIB` | Caminho da biblioteca PDM |
| `-VaultCredentialPath` | `DCA_VAULT_CREDENTIAL` | Credencial protegida do PDM |
| `-OutputDelayMilliseconds` | `10` | Atraso entre linhas de saída |
| `-NoVaultApi` | desativado | Pesquisa apenas arquivos locais disponíveis |
| `-Details` | desativado | Exibe caminhos e diagnósticos adicionais |
| `-Preview` | desativado | Não altera o Teamcenter |
| `-RecoverExisting` | desativado | Tenta reutilizar Item e revisão existentes |
| `-OriginalTifOnly` | desativado | Pesquisa somente `.TIF` em Desenhos Originais e importa como Dataset type `TIF`, sem substituir Datasets existentes |
| `-RetryReport` | vazio | Reprocessa falhas de um CSV anterior |

---

## Pesquisa no PDM

### Pesquisa por código

Uma pesquisa parcial não exige curingas:

```text
AMS 22
```

Curingas são suportados em pesquisas por código:

```text
AMS 22*
*2248*
BR50??A-00
```

| Curinga | Significado |
| --- | --- |
| `*` | Zero ou mais caracteres |
| `?` | Exatamente um caractere |

Pesquisas separadas por vírgula são processadas na ordem:

```text
1000359,1000359-2,AMS 2248
```

Pesquisas repetidas são permitidas. O documento já escolhido aparece marcado como
`escolhido anteriormente`.

### Seleção de resultados

| Entrada | Resultado |
| --- | --- |
| `2` | Seleciona o resultado 2 |
| `1,2,4` | Seleciona vários resultados |
| `1-3` | Seleciona um intervalo |
| `T` ou `TODOS` | Seleciona todos |
| `T-2,5` | Seleciona todos, exceto 2 e 5 |

Um único resultado é selecionado automaticamente.

### Pesquisa por pasta

A pesquisa por pasta exige o nome completo.

| Entrada | Comportamento |
| --- | --- |
| `\NomeCompleto` ou `/NomeCompleto` | Importa diretamente os documentos válidos |
| `\\NomeCompleto` ou `//NomeCompleto` | Abre uma seleção dos documentos |

Exemplos:

```text
\MIL
\\MIL
/MIL
//MIL
```

O nome não aceita curingas, `..` ou caracteres inválidos em nomes de pasta.
Somente arquivos suportados dentro da categoria reconhecida são preparados.

---

## Plano e relatório

Antes da confirmação do lote, o script apresenta:

- ambiente selecionado;
- documentos encontrados;
- categoria e tipo;
- revisão prevista;
- estado no PDM;
- workflow previsto;
- configurações ausentes;
- destinos existentes, quando aplicável.

No ambiente `Processo`, a execução do lote exige confirmar digitando `SIM`.

### Logs

Cada execução inicia um log em:

```text
DCA_TEMP_FOLDER\logs\DCAtoPLM_<EXECUCAO>.log
```

As linhas do log incluem horário e nível (`[INFO]`, `[AVISO]`, `[ERRO]` ou
`[DET]`). Os detalhes são registrados mesmo sem `-Details`; o cabeçalho inclui
o contexto da execução e o rodapé informa duração e código de saída.

O relatório é criado em:

```text
DCA_TEMP_FOLDER\reports\DCAtoPLM_<EXECUCAO>.csv
```

O relatório pode ser usado por `-RetryReport`. Os arquivos podem conter códigos,
caminhos, usuários e configurações internas; revise antes de compartilhar.

### Tratamento de erros

Documentos individuais são processados separadamente. Uma falha não impede a
continuação dos demais documentos, exceto em falhas anteriores ao processamento
do lote, como função ausente ou falha estrutural.

Documentos Obsoletos são removidos do lote e registrados como ignorados.
Arquivos da pasta excluída configurada em `DCA_EXCLUDED_FOLDERS` também são
ignorados.

---

## Fluxos do Teamcenter

### Criação de Item

Aplicável a `Original`, `Processo`, `NormaExterna`, `XXDA` e `XXRE`.

1. Validar a configuração do tipo.
2. Criar o Item.
3. Criar ou localizar a revisão.
4. Preparar o arquivo.
5. Importar o Dataset.
6. Solicitar workflow, quando aplicável.

Se o código já existir no fluxo normal, o Item não é criado automaticamente e o
documento é registrado como falha.

### `DatasetOnly`

Aplicável a `FP - XXRE Dimensional`. O PDF é anexado à revisão existente do
Item de Processo cujo código corresponde ao código do documento acrescido de
`-FP`.

1. Localizar o Item existente.
2. Localizar a revisão esperada.
3. Validar o destino.
4. Importar somente o PDF.
5. Se o Dataset PDF ainda não tiver status, solicitar o workflow de aprovação
   para a revisão `ItemRevision` que contém o Dataset quando o estado PDM for
   `Aprovado` ou `Verificado`. O workflow não é iniciado diretamente no objeto PDF.

O Dataset é nomeado com a revisão e `HSRE DIMENSIONAL` ao final do código do
documento, evitando colisão com o Dataset normal do Processo. O PDF original
permanece inalterado; a importação acrescenta um Dataset sem remover os que já
estão associados à revisão. Se o Dataset HSRE já existir com `PDF_Reference`,
ele não é importado novamente; se existir incompleto, o PDF é carregado nele.

Não cria Item nem revisão.

### `RecoverExisting`

Com `-RecoverExisting`, o script tenta localizar um Item e uma revisão existentes
antes de preparar o arquivo.

O fluxo é usado para recuperar uma importação anterior ou reutilizar o destino
no Teamcenter sem criar novamente o Item. Para Processos, o novo Dataset recebe
a revisão e `HSRE DIMENSIONAL` ao final do nome, preservando o Dataset existente.

### Workflows

Após importar os Datasets sem exceção, o workflow é solicitado conforme o estado
PDM:

| Estado PDM | Comportamento |
| --- | --- |
| `Aprovado` | Solicita `DCA_TC_APPROVED_WORKFLOW` |
| `Verificado` | Solicita `DCA_TC_APPROVED_WORKFLOW` |
| `Obsoleto` | Ignorado; não é enviado ao Teamcenter |
| Outro estado | Importa sem solicitar workflow |

Documentos `DatasetOnly`, XXDA e XXRE seguem as regras específicas do lote e da
categoria.

---

## Folhas NDT

Os desenhos ficam em uma pasta chamada `Folhas NDT`. Os PDFs correspondentes
ficam em `Folhas NDT PDF`.

O nome do desenho identifica:

- código;
- tipo da folha: `MPI` ou `FPI`;
- revisão.

O script:

1. Associa o desenho ao PDF correspondente.
2. Lê aprovador e data de aprovação do cartão do desenho.
3. Valida um Processo DCA com o mesmo código no lote ou no Teamcenter.
4. Cria o Item e a revisão NDT.
5. Importa o PDF como Dataset.
6. Importa o desenho `.SLDDRW` como outro Dataset.
7. Solicita workflow, quando aplicável.
8. Vincula o desenho à Pasta NDT do Processo correspondente.

A associação usa:

- `DCA_TC_NDT_DRAWING_DATASET_TYPE`;
- `DCA_TC_NDT_DRAWING_TOOL`;
- `DCA_TC_NDT_DRAWING_REFERENCE`.

Uma Folha NDT sem Processo correspondente é removida antes da confirmação do
lote.

---

## Documentos Word e Excel

XXDA e XXRE aceitam:

- `.doc`
- `.docx`
- `.xls`
- `.xlsx`
- `.xlsm`

Esses documentos usam os tipos de Item e revisão específicos configurados em
`DCA_TC_TEST_XXDA_*`, `DCA_TC_TEST_XXRE_*`,
`DCA_TC_PROCESS_XXDA_*` e `DCA_TC_PROCESS_XXRE_*`.

Nos nomes de XXDA/XXRE, o prefixo e o número do código podem ser separados por
hífen ou espaço, e a descrição pode começar após hífen ou sublinhado. Por
exemplo, `DCARE 01 CONTROLE` e `ELEBRE-005-PLANILHA` são normalizados,
respectivamente, para os códigos `DCARE-01` e `ELEBRE-005`.

A revisão é obtida do cartão PDM ou solicitada ao usuário. Revisões válidas
devem ter até 32 caracteres e conter apenas letras, números, ponto, sublinhado
ou hífen.

No ambiente Teamcenter de Processo, revisões numéricas de XXDA e XXRE com até
três dígitos são completadas à esquerda com zeros (`5` → `005`, `12` → `012`).

O Dataset usa a configuração correspondente ao formato:

- Word `.doc`;
- Word `.docx`;
- Excel `.xls`;
- Excel `.xlsx`;
- Excel `.xlsm`.

---

## Preparação dos arquivos

O arquivo original não é alterado.

Antes da importação:

1. Confirma o arquivo no PDM ou baixa o arquivo para o cache local.
2. Cria uma cópia em `DCA_TEMP_FOLDER`.
3. Substitui caracteres inválidos em nomes de Windows.
4. Para PDFs, valida existência, extensão, tamanho e assinatura `%PDF-`.
5. Para Word/Excel, valida existência, extensão e tamanho.
6. Entrega o caminho temporário ao assembly de integração.

Os arquivos temporários não são removidos automaticamente.

---

## Autenticação no PDM

Para criar um arquivo de credencial protegido:

```powershell
Get-Credential |
  Export-Clixml -Path "C:\Secure\vault-credential.xml"
```

Informe o caminho em `DCA_VAULT_CREDENTIAL`.

A credencial fica normalmente vinculada ao usuário e ao computador que a criou.
Sem credencial, o script tenta `LoginAuto` usando a sessão atual do Windows.

---

## Ambientes do Teamcenter

Selecione o ambiente em `.env`:

```ini
DCA_TC_ENV=Teste
```

ou:

```ini
DCA_TC_ENV=Processo
```

No ambiente `Processo`, o script exige confirmação geral digitando `SIM`.

Revise:

- URLs e contas;
- tipos de Item e revisão;
- propriedades obrigatórias;
- tipos de Dataset;
- workflows;
- assembly de integração;
- permissões.

---

## Procedimento recomendado para produção

1. Copie `example.env` para `.env`.
2. Ajuste o vault, o PDM e os assemblys.
3. Confirme os tipos de Item e revisão.
4. Confirme os tipos e referências de Dataset.
5. Execute o mesmo lote com `-Preview`.
6. Revise o plano e as revisões extraídas.
7. Execute um documento controlado.
8. Confirme o Item, a revisão, o Dataset e o workflow no Teamcenter.
9. Execute lotes maiores somente após o teste.

---

## Segurança

- Nunca envie `.env`, senhas ou credenciais ao repositório.
- Não publique URLs internas do Teamcenter.
- Não publique nomes internos de objetos de negócio sem autorização.
- Mantenha assemblies fora do repositório.
- Use contas com o menor conjunto necessário de permissões.
- Revise logs e relatórios antes de compartilhá-los.
- Execute mudanças de produção somente em ambiente autorizado.

---

## Códigos de saída

| Código | Situação |
| --- | --- |
| `0` | Lote concluído com sucesso |
| `0` | Preview concluído |
| `0` | Operação cancelada antes das alterações |
| `1` | Falha no fluxo principal |
| `1` | Função ou arquivo obrigatório ausente |
| `1` | Um ou mais documentos falharam |
| `1` | Destino `DatasetOnly` ou `RecoverExisting` não validado |

---

## Validação de sintaxe

Valida os scripts sem executar a aplicação:

```powershell
$files = @(
  Get-Item ".\import_dcaPdfToTeamcenter.ps1"
  Get-ChildItem ".\functions" -Recurse -Filter "*.ps1"
)

foreach ($file in $files) {
  $tokens = $null
  $errors = $null

  [System.Management.Automation.Language.Parser]::ParseFile(
    $file.FullName,
    [ref]$tokens,
    [ref]$errors
  ) | Out-Null

  if ($errors.Count -gt 0) {
    Write-Host "Erros em: $($file.FullName)" -ForegroundColor Red
    $errors | ForEach-Object {
      Write-Host "Linha $($_.Extent.StartLineNumber): $($_.Message)"
    }
    exit 1
  }
}

Write-Host "Sintaxe do PowerShell OK" -ForegroundColor Green
```

Essa validação não confirma métodos de assembly, objetos no Teamcenter,
templates de workflow ou disponibilidade do PDM.

---

## Solução de problemas

### Item já existe

Verifique se o código foi importado anteriormente. No fluxo normal, uma
duplicidade não cria um novo Item. Use `-RecoverExisting` quando a intenção é
reutilizar o destino existente.

### PDF não disponível

Confirme:

- autenticação no PDM;
- caminho do vault;
- permissões de leitura;
- cache local;
- extensão `.pdf`;
- acesso ao arquivo.

### Dataset não anexado

Revise o assembly de integração, `DCA_IMPORTER_PATH`, o método `ImportarPDF`,
`DatasetId`, `DatasetRev`, o caminho temporário e as permissões de Dataset.

O sucesso da chamada ao assembly não garante por si só que o PDF foi anexado.
Confirme o resultado no Teamcenter.

### Destino de Dataset não encontrado

Confira o código do Item, a revisão no cartão PDM ou no nome do arquivo,
`DCA_PDM_VAR_DATASET_REVISION`, `DCA_TC_DATASET_COMPANY` e o ambiente
selecionado.

### Workflow não iniciado

Confira:

- estado PDM;
- `DCA_TC_APPROVED_WORKFLOW`;
- existência do template;
- compatibilidade com o tipo de revisão;
- permissões no Teamcenter.

### Folha NDT ignorada

Confirme:

- a existência de `Folhas NDT`;
- o tipo `MPI` ou `FPI`;
- o PDF correspondente em `Folhas NDT PDF`;
- a revisão;
- o Processo DCA correspondente;
- os tipos e propriedades NDT.

---

## Limitações

- O projeto depende da estrutura e das convenções atuais do vault DCA.
- Objetos, propriedades e workflows são específicos de cada ambiente.
- A integração do PDF depende do assembly instalado.
- A conclusão real de um workflow depende do template e dos handlers.
- Arquivos temporários não são removidos automaticamente.
- Uma integração bem-sucedida deve ser confirmada por inspeção no Teamcenter.
- Uma Folha NDT importada antes de seu Processo pode não ser vinculada
  posteriormente em outra execução.

---

## Aviso

Este repositório contém integração específica de ambiente. Antes de usar em outra
empresa ou estação:

- substitua todos os valores de exemplo;
- revise segurança e credenciais;
- configure corretamente PDM e vault;
- valide os objetos de negócio;
- valide os templates de workflow;
- valide o assembly de integração;
- execute testes controlados fora de produção.
