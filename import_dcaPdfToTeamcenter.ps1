# ============================================================
# DCAtoPLM - IMPORTACAO DO PDM PARA O TEAMCENTER
# ============================================================
# Coordena configuracao, pesquisa no PDM, preparacao do lote,
# criacao ou recuperacao no Teamcenter, importacao de Datasets,
# workflows, vinculos NDT, relatorio CSV e resumo da execucao.
# As operacoes especificas permanecem em functions.
# ============================================================

# ============================================================
# PARAMETROS DE EXECUCAO
# ============================================================
param(
  [string]$SearchRoot = $env:DCA_ROOT,

  [string]$SourceCode,

  [string]$ItemName,

  # Nome da view local do Vault. O valor do .env tem prioridade.
  [string]$VaultName = $env:DCA_VAULT_NAME,

  [string]$PdmLibraryPath = $env:DCA_PDM_LIB,

  [System.IO.FileInfo]$VaultCredentialPath = $env:DCA_VAULT_CREDENTIAL,

  [ValidateRange(0, 2000)]
  [int]$OutputDelayMilliseconds = 10,

  # Ignora a API do PDM e pesquisa somente nos arquivos locais.
  [switch]$NoVaultApi,

  # Exibe caminhos, propriedades tecnicas e diagnosticos adicionais.
  [switch]$Details,

  # Pesquisa todos os resultados e exporta aprovador e data do PDM para Excel.
  [switch]$ExportExcel,

  # Valida o lote sem criar objetos no Teamcenter.
  [switch]$Preview,

  # Quando o Item ja existir, tenta localizar a revisao esperada
  # e importar o PDF sem criar novamente o Item.
  [switch]$RecoverExisting,

  # Pesquisa somente arquivos .TIF de Desenhos Originais e os importa
  # como Dataset type "tif", preservando Datasets ja existentes.
  [switch]$OriginalTifOnly,

  # Pesquisa os codigos informados somente em FP - XXRE Dimensional.
  [switch]$XXREDimensionalOnly,

  # Atualiza aprovador e data de aprovacao em revisoes existentes
  # do Teamcenter, utilizando os valores atuais do PDM.
  # Nao cria Items, nao importa Datasets e nao inicia workflows.
  [switch]$RecoverData,

  # Reprocessa as falhas registradas em um relatorio CSV anterior.
  # O arquivo original permanece inalterado e uma nova execucao
  # gera um novo log e um novo relatorio.
  [string]$RetryReport
)

# ============================================================
# CONFIGURACAO E ESTADO DA EXECUCAO
# ============================================================
#
# O arquivo .env, quando presente, e carregado no escopo do processo atual.
# As variaveis ficam disponiveis para o script principal e
# para todos os arquivos carregados por dot source.
function Import-DcaEnvironmentFile {
  param(
    [Parameter(Mandatory)]
    [string]$FilePath
  )

  if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
    throw "Arquivo de configuracao nao encontrado: '$FilePath'."
  }

  foreach ($lineText in Get-Content -LiteralPath $FilePath -Encoding UTF8) {
    $line = ([string]$lineText).Trim()

    if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#")) {
      continue
    }

    $separator = $line.IndexOf("=")
    if ($separator -le 0) { continue }

    $name = $line.Substring(0, $separator).Trim()
    if ([string]::IsNullOrWhiteSpace($name)) { continue }

    $value = $line.Substring($separator + 1).Trim()

    [System.Environment]::SetEnvironmentVariable(
      $name,
      $value,
      [System.EnvironmentVariableTarget]::Process
    )
  }
}

# O .env deve permanecer fora do repositorio porque pode conter
# caminhos internos, usuarios, servidores e credenciais.
$environmentFilePath =
Join-Path `
  -Path $PSScriptRoot `
  -ChildPath ".env"

if (Test-Path -LiteralPath $environmentFilePath -PathType Leaf) {
  Import-DcaEnvironmentFile `
    -FilePath $environmentFilePath
}
elseif ([string]::IsNullOrWhiteSpace($SearchRoot)) {
  throw (
    "Arquivo de configuracao nao encontrado: '$environmentFilePath'. " +
    "Configure DCA_ROOT, use -SearchRoot ou defina as variaveis " +
    "em DCAtoPLM.local.bat."
  )
}

$ErrorActionPreference =
"Stop"

# Estado compartilhado pela execucao atual.
#
# DcaVault:
#   Mantem a conexao autenticada com o Vault.
#
# DcaVaultTried:
#   Impede tentativas repetidas de conexao quando o Vault nao
#   estiver disponivel.
#
# TeamcenterItemLookupCache:
#   Evita consultar repetidamente o mesmo codigo no Teamcenter.
$script:DcaVault = $null
$script:DcaVaultTried = $false
Set-Variable -Name "DcaPdmStateCache" -Scope Script -Value ([System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase))
Set-Variable -Name "DcaPdmCardCache" -Scope Script -Value ([System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase))

# Tempos acumulados das pesquisas de pasta realizadas durante
# a execucao atual.
$script:DcaFolderSearchTotalSeconds =
0.0

$script:DcaFolderPdmReadTotalSeconds =
0.0

$script:DcaFolderTotalSeconds =
0.0

$script:DcaFolderLoadCount =
0

$script:DcaFolderDocumentCount =
0

$script:TeamcenterItemLookupCache =
[System.Collections.Generic.Dictionary[string, object]]::new(
  [System.StringComparer]::OrdinalIgnoreCase
)

# Processos criados nesta execucao, usados no vinculo com a Pasta NDT.
$script:DcaCreatedProcessRevisions =
[System.Collections.Generic.Dictionary[string, object]]::new(
  [System.StringComparer]::OrdinalIgnoreCase
)

# Os valores do .env possuem prioridade sobre os parametros
# definidos na assinatura do script.
if (-not [string]::IsNullOrWhiteSpace($env:DCA_VAULT_NAME)) {
  $VaultName = $env:DCA_VAULT_NAME
}

if (-not [string]::IsNullOrWhiteSpace($env:DCA_PDM_LIB)) {
  $PdmLibraryPath = $env:DCA_PDM_LIB
}

if (-not [string]::IsNullOrWhiteSpace($env:DCA_ROOT)) {
  $SearchRoot = $env:DCA_ROOT
}

if (-not [string]::IsNullOrWhiteSpace($env:DCA_VAULT_CREDENTIAL)) {
  $VaultCredentialPath = $env:DCA_VAULT_CREDENTIAL
}

# Mantem a entrada e a saida do console em UTF-8.
# A falha desta configuracao nao deve interromper a importacao.
try {
  [Console]::InputEncoding = [System.Text.Encoding]::UTF8
  [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
}
catch {
}

# ============================================================
# CARREGAMENTO DOS ARQUIVOS DE FUNCOES
# ============================================================
#
# Os caminhos abaixo sao relativos a pasta raiz do projeto,
# representada por $PSScriptRoot.
#
# Os modulos sao carregados por responsabilidade e em uma ordem
# previsivel:
#   1. funcoes compartilhadas de saida e relatorio;
#   2. integracao com o PDM;
#   3. preparacao e apresentacao do plano;
#   4. pesquisa e selecao dos documentos;
#   5. integracao com o Teamcenter.
#
# Cada caminho e relativo a pasta raiz representada por
# $PSScriptRoot.

$functionFiles =
@(
  # Funcoes compartilhadas: saida e interface.
  "functions\shared_modules\output_functions.ps1",

  # Logs da execucao e relatorio CSV do lote.
  "functions\shared_modules\reporting_functions.ps1",

  # PDM: conexao, arquivos, NDT, nomes e cartoes de dados.
  "functions\pdm_modules\pdm_connection.ps1",
  "functions\pdm_modules\pdm_files.ps1",
  "functions\pdm_modules\pdm_ndt_files.ps1",
  "functions\pdm_modules\pdm_filename_parser.ps1",
  "functions\pdm_modules\pdm_card_reader.ps1",
  "functions\pdm_modules\pdm_document_metadata.ps1",

  # Preparacao do PDF, entrada da pesquisa e plano.
  "functions\import_plan_modules\import_pdf_preparation.ps1",
  "functions\import_plan_modules\import_ndt_preparation.ps1",
  "functions\import_plan_modules\import_search_input.ps1",
  "functions\import_plan_modules\import_plan_display.ps1",

  # Pesquisa e selecao dos documentos.
  "functions\search_modules\search_folder_documents.ps1",
  "functions\search_modules\search_folder_navigation.ps1",
  "functions\search_modules\search_folder_selection.ps1",
  "functions\search_modules\search_folder_lookup.ps1",
  "functions\search_modules\search_code_lookup.ps1",

  # Teamcenter: estado, conexao, consultas, criacao e workflow.
  "functions\teamcenter_modules\teamcenter_state.ps1",
  "functions\teamcenter_modules\teamcenter_connections.ps1",
  "functions\teamcenter_modules\teamcenter_query_properties.ps1",
  "functions\teamcenter_modules\teamcenter_item_lookup.ps1",
  "functions\teamcenter_modules\teamcenter_dataset.ps1",
  "functions\teamcenter_modules\teamcenter_creation_helpers.ps1",
  "functions\teamcenter_modules\teamcenter_creation.ps1",
  "functions\teamcenter_modules\teamcenter_recover_data.ps1",
  "functions\teamcenter_modules\teamcenter_workflow.ps1"
)

# Valida cada arquivo antes do dot source. Se um modulo estiver
# ausente, o fluxo e interrompido antes de qualquer pesquisa,
# conexao ou alteracao externa.
foreach ($functionRelativePath in $functionFiles) {

  $functionFilePath =
  Join-Path `
    -Path $PSScriptRoot `
    -ChildPath $functionRelativePath

  if (-not (
      Test-Path `
        -LiteralPath $functionFilePath `
        -PathType Leaf
  )) {

    Write-Host (
      "Algo deu errado: arquivo de funcoes nao encontrado:"
    ) -ForegroundColor Red

    Write-Host (
      $functionFilePath
    ) -ForegroundColor Red

    exit 1
  }

  . $functionFilePath
}

# Verifica se todas as funcoes exigidas pelo fluxo estao disponiveis.
# Essa validacao confirma tanto a existencia dos arquivos quanto a
# presenca das funcoes esperadas dentro de cada modulo.
#
# A execucao e interrompida antes da pesquisa caso alguma funcao
# obrigatoria nao tenha sido carregada.
$requiredFunctions =
@(
  # Saida e interface.
  "Write-Section",
  "Write-AnimatedLine",
  "Write-SearchResultLine",
  "Write-Success",
  "Write-Failure",
  "Write-Warn",
  "Write-Info",

  # Logs e relatorios.
  "Initialize-DcaExecutionArtifacts",
  "Export-DcaApprovalExcel",
  "Get-DcaExpectedTeamcenterHost",
  "Test-DcaStartupConfiguration",
  "Invoke-DcaControlledRetry",
  "Stop-DcaExecutionLog",
  "Export-DcaBatchReport",
  "Import-DcaRetryReport",

  # PDM e cartao de dados.
  "Get-DcaVault",
  "Remove-DcaUnclosedDelimiterTail",
  "Get-NormaCodeFromText",
  "ConvertFrom-PdfFileName",
  "Test-DcaCodeMatch",
  "Get-DcaPdmFileState",
  "Test-DcaExcludedFolderPath",
  "Get-DcaPdmCardVariableValue",
  "Get-DcaCardRevisionVariableNames",
  "Convert-DcaOriginalDescription",
  "Search-DcaVaultPdfEntries",
  "Get-DcaDiskPdfEntries",
  "Confirm-DcaLocalPdf",
  "Find-DcaNdtPdfEntry",
  "Get-DcaPdmVariableValue",
  "Update-DcaMatchRevisionFromCard",
  "Update-DcaMatchDescriptionFromCard",

  # Pesquisa e selecao.
  "Get-DcaDocumentsFromFolderPath",
  "Select-DcaDocumentsWithFolderNavigation",
  "Select-DcaDocumentsFromFolder",
  "Select-DcaPdfsByFolder",
  "Select-DcaPdfByCode",

  # Preparacao e plano.
  "Copy-PdfToTemporaryFolder",
  "Resolve-DcaNdtSelectedFiles",
  "Get-DcaSearchCodeList",
  "Get-DcaFolderSearchMode",
  "Test-DcaFolderSearch",
  "Get-DcaFolderSearchPattern",
  "Get-DcaConfiguredEnvironmentName",
  "Show-DcaImportPlan",

  # Teamcenter: conexao, consultas, configuracao dos tipos,
  # construcao das entradas SOA, criacao, Dataset e workflow.
  "Confirm-TeamcenterImporter",
  "Get-TeamcenterSettings",
  "Connect-Teamcenter",
  "Get-TeamcenterMethod",
  "Get-TeamcenterConnection",
  "Import-TeamcenterQueryAssemblies",
  "Get-TeamcenterRevision",
  "Get-TeamcenterModelPropertyText",
  "Show-DcaTeamcenterRevisionProperties",
  "Test-DcaTeamcenterItemExists",
  "Find-DcaTeamcenterItemBySavedQuery",
  "Find-DcaTeamcenterItemRevision",
  "Find-DcaProcessRevisionByCode",
  "Find-DcaNdtRevisionsByCode",
  "Get-DcaTargetFolderInfo",
  "Get-DcaTeamcenterFolder",
  "Add-DcaObjectToFolder",
  "Get-TeamcenterDataManagementService",
  "Get-TeamcenterServiceErrors",
  "Get-DcaClientRevisionInfo",
  "Get-DcaTeamcenterItemCode",
  "Get-DcaTypeConfiguration",
  "Get-DcaIntegerPropertyNames",
  "Get-DcaCreateInputPropertyText",
  "New-DcaCreateInputObject",
  "Get-DcaCreatedObjects",
  "Set-DcaObjectMemberValue",
  "Show-DcaTeamcenterRevisionDatasets",
  "Test-DcaTeamcenterDatasetExists",
  "Test-DcaTeamcenterDatasetTypeExists",
  "Test-DcaTeamcenterDatasetHasPdfReference",
  "Import-TeamcenterPdf",
  "Import-TeamcenterPdfAsAdditionalDataset",
  "Import-DcaNdtDrawing",
  "Import-DcaOriginalTif",
  "Copy-TifToTemporaryFolder",
  "Add-DcaNdtDrawingToProcessFolder",
  "Show-DcaNdtImportLocation",
  "New-DcaTeamcenterItem",
  "Start-TeamcenterWorkflow",
  "Set-DcaRecoverApprovalData"
)

$missingFunctions =
[System.Collections.Generic.List[string]]::new()

foreach ($requiredFunction in $requiredFunctions) {

  $loadedFunction =
  Get-Command `
    -Name $requiredFunction `
    -CommandType Function `
    -ErrorAction SilentlyContinue

  if ($null -eq $loadedFunction) {

    $missingFunctions.Add(
      $requiredFunction
    )
  }
}

if ($missingFunctions.Count -gt 0) {

  Write-Host (
    "Algo deu errado: uma ou mais funcoes obrigatorias " +
    "nao foram carregadas."
  ) -ForegroundColor Red

  foreach ($missingFunction in $missingFunctions) {

    Write-Host (
      "  - $missingFunction"
    ) -ForegroundColor Red
  }

  exit 1
}

# ============================================================
# FUNCOES AUXILIARES DO FLUXO PRINCIPAL
# ============================================================
# Estados do PDM que nao devem subir ao Teamcenter.
# Ignora maiusculas/minusculas e acentos; aceita masculino/feminino.
function Test-DcaPdmStateBlocked {
  param([string]$State)

  $text = ([string]$State).Trim().Normalize([System.Text.NormalizationForm]::FormD)
  $text = ($text -replace '\p{Mn}', '').ToUpperInvariant()

  return $text -match '^(OBSOLET[OA]|CANCELAD[OA]|CORRIGIR)$'
}

function Test-DcaAelItem {
  param(
    [string]$ItemCode,
    [string]$FileName,
    [string]$FullPath
  )

  return Test-DcaExcludedFolderPath -Path $FullPath
}

function Get-DcaBaseObject {
  param($Object)

  if ($null -eq $Object) { return $null }
  if ($null -ne $Object.PSObject.BaseObject) { return $Object.PSObject.BaseObject }
  return $Object
}

function Get-DcaImportLocationKey {
  param([string]$DocumentType, [string]$ItemCode)
  return ("{0}|{1}" -f $DocumentType.Trim(), $ItemCode.Trim()).ToUpperInvariant()
}

function ConvertTo-DcaVariableNames {
  param(
    [Parameter(Mandatory)][string]$Value,
    [Parameter(Mandatory)][string]$EnvironmentName
  )

  $names = @(
    $Value -split '[|;]' |
      ForEach-Object { ([string]$_).Trim() } |
      Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
      Select-Object -Unique
  )

  if ($names.Count -eq 0) {
    throw "$EnvironmentName nao possui nenhum nome de variavel valido no arquivo .env."
  }

  return $names
}

function Get-DcaValidFilePathFromOutput {
  param(
    [Parameter(Mandatory)][object[]]$Outputs,
    [Parameter(Mandatory)][string]$Operation
  )

  $paths = @(
    $Outputs |
      Where-Object { $_ -is [string] } |
      ForEach-Object {
      $path = ([string]$_).Trim()
      if (-not [string]::IsNullOrWhiteSpace($path) -and
        (Test-Path -LiteralPath $path -PathType Leaf)) {
        $path
      }
    }
  )

  if ($paths.Count -eq 0) {
    throw "$Operation nao retornou um caminho de arquivo valido."
  }

  return [string]$paths[-1]
}

function Get-DcaElapsedSeconds {
  param($Duration)

  if ($null -eq $Duration) { return $null }
  return [Math]::Round([double]$Duration.TotalSeconds, 2)
}

function Get-DcaResultSecondsTotal {
  param(
    [Parameter(Mandatory)][object[]]$Results,
    [Parameter(Mandatory)][string]$PropertyName
  )

  $total = (
    $Results |
      Where-Object { $null -ne $_.$PropertyName } |
      Measure-Object -Property $PropertyName -Sum
  ).Sum

  if ($null -eq $total) { return 0.0 }
  return [double]$total
}

function New-DcaBatchResult {
  param(
    [Parameter(Mandatory)]$Document,
    [string]$TeamcenterCode,
    [bool]$ItemCreated,
    [bool]$PdfImported,
    [bool]$NdtDrawingImported,
    [bool]$PdfImportedThisRun,
    [bool]$DatasetAlreadyExists,
    [bool]$WorkflowStarted,
    [bool]$Succeeded,
    [Parameter(Mandatory)][datetime]$StartedAt,
    [Parameter(Mandatory)][datetime]$FinishedAt,
    $DestinationDuration,
    $PdfPreparationDuration,
    $DatasetLookupDuration,
    $PdfImportDuration,
    $WorkflowDuration,
    [AllowNull()][string]$ErrorMessage
  )

  [PSCustomObject]@{
    ItemCode = $Document.ItemCode
    ItemName = $Document.ItemName
    TeamcenterCode = $TeamcenterCode
    ClientRevision = $Document.ClientRevision
    DocumentType = $Document.DocumentType
    PdmState = $Document.PdmState
    Approver = [string]$Document.Approver
    ApprovalDate = [string]$Document.ApprovalDate
    Operation = [string]$Document.RequestedMode
    ItemCreated = $ItemCreated
    PdfImported = $PdfImported
    NdtDrawingImported = $NdtDrawingImported
    PdfImportedThisRun = $PdfImportedThisRun
    DatasetAlreadyExists = $DatasetAlreadyExists
    WorkflowStarted = $WorkflowStarted
    Succeeded = $Succeeded
    DocumentStartedAt = $StartedAt.ToString("yyyy-MM-dd HH:mm:ss")
    DocumentFinishedAt = $FinishedAt.ToString("yyyy-MM-dd HH:mm:ss")
    DurationSeconds = [Math]::Round(($FinishedAt - $StartedAt).TotalSeconds, 2)
    DestinationSeconds = Get-DcaElapsedSeconds $DestinationDuration
    PdfPreparationSeconds = Get-DcaElapsedSeconds $PdfPreparationDuration
    DatasetLookupSeconds = Get-DcaElapsedSeconds $DatasetLookupDuration
    PdfImportSeconds = Get-DcaElapsedSeconds $PdfImportDuration
    WorkflowSeconds = Get-DcaElapsedSeconds $WorkflowDuration
    SourceFile = [string]$Document.SelectedPdf.File.FullName
    NdtPdfFile = if ($null -ne $Document.NdtPdfFile) {
      [string]$Document.NdtPdfFile.FullName
    } else {
      ""
    }
    NdtDrawingFile = if ($null -ne $Document.NdtDrawingFile) {
      [string]$Document.NdtDrawingFile.FullName
    } else {
      ""
    }
    ErrorMessage = $ErrorMessage
  }
}

function New-DcaRetrySelectedDocument {
  param([Parameter(Mandatory)]$RetryRow)

  $sourcePath = [string]$RetryRow.SourceFile
  $sheetType = ""

  if ([string]$RetryRow.DocumentType -eq "NDT" -and
    $sourcePath -match '(?i)\[(?<NdtType>MPI|FPI)\]') {
    $sheetType = ([string]$Matches.NdtType).ToUpperInvariant()
  }

  $file = [PSCustomObject]@{
    Name = [System.IO.Path]::GetFileName($sourcePath)
    BaseName = [System.IO.Path]::GetFileNameWithoutExtension($sourcePath)
    FullName = $sourcePath
    FromVault = $true
  }

  [PSCustomObject]@{
    SelectedPdf = [PSCustomObject]@{
      File = $file
      SourceCode = [string]$RetryRow.ItemCode
      ClientRevision = [string]$RetryRow.ClientRevision
      DocumentTitle = [string]$RetryRow.ItemName
      DocumentType = [string]$RetryRow.DocumentType
      NdtSheetType = $sheetType
      TypeDisplayName = [string]$RetryRow.DocumentType
      CodeParsed = $true
      PdmState = [string]$RetryRow.PdmState
      FolderImport = $true
      TeamcenterItem = $null
      TeamcenterRevision = $null
      RetryMode = if ([string]::IsNullOrWhiteSpace([string]$RetryRow.RetryMode)) {
        "CreateItem"
      } else {
        [string]$RetryRow.RetryMode
      }
      Approver = [string]$RetryRow.Approver
      ApprovalDate = [string]$RetryRow.ApprovalDate
      PreviousError = [string]$RetryRow.PreviousError
    }
  }
}

function Show-DcaNdtLinkResult {
  param(
    [Parameter(Mandatory)]$Result,
    [Parameter(Mandatory)][string]$ItemCode,
    [switch]$ProcessJustCreated
  )

  switch ([string]$Result.Status) {
    "Vinculado" {
      Write-Success "NDT vinculado a Pasta NDT do Processo '$ItemCode'."
    }
    "JaVinculado" {
      Invoke-DcaDetail {
        Write-Host "  O NDT ja estava vinculado ao Processo '$ItemCode'." -ForegroundColor DarkGray
      }
    }
    "ProcessoNaoEncontrado" {
      if ($ProcessJustCreated) {
        Write-Warn "O Processo '$ItemCode' foi criado, mas ainda nao foi localizado para receber o vinculo NDT."
      }
      else {
        Invoke-DcaDetail { Write-Host "  NDT '$ItemCode' sem Processo." -ForegroundColor DarkGray }
      }
    }
    "NaoConfirmado" {
      Write-Warn "O vinculo do NDT '$ItemCode' foi solicitado, mas nao foi confirmado."
    }
    "Erro" {
      Write-Warn "O NDT foi importado, mas o vinculo falhou: $($Result.ErrorMessage)"
    }
    default {
      Write-Warn "O vinculo do NDT retornou estado inesperado: '$($Result.Status)'."
    }
  }
}

function Show-DcaDocumentTimes {
  param(
    [string]$Title = "Tempo das principais etapas:",
    [string]$DocumentFileKind = "PDF",
    $Destination,
    $PdfPreparation,
    $DatasetLookup,
    $PdfImport,
    $Workflow,
    [Parameter(Mandatory)]$Total,
    [bool]$DatasetAlreadyExists,
    [bool]$DatasetLookupRequired,
    [bool]$Failure
  )

  Write-Host ""
  Write-Host "  $Title" -ForegroundColor Cyan

  $preparationLabel = if ($DocumentFileKind -ieq "TIF") { "Preparacao do TIF" } else { "Preparacao do PDF" }
  $importLabel = if ($DocumentFileKind -ieq "TIF") { "Importacao do TIF" } else { "Importacao do PDF" }
  $times = [ordered]@{}
  $times["Destino Teamcenter"] = $Destination
  $times[$preparationLabel] = $PdfPreparation
  $times["Busca do Dataset"] = $DatasetLookup
  $times[$importLabel] = $PdfImport
  $times["Workflow"] = $Workflow

  foreach ($entry in $times.GetEnumerator()) {
    if ($null -ne $entry.Value) {
      Write-Host ("    {0,-22} {1,8:N2} s" -f ($entry.Key + ":"), $entry.Value.TotalSeconds) -ForegroundColor DarkGray
    }
    elseif ($entry.Key -eq "Busca do Dataset" -and -not $DatasetLookupRequired) {
      Write-Host "    Busca do Dataset:       nao necessaria" -ForegroundColor DarkGray
    }
    elseif ($entry.Key -eq $importLabel -and $DatasetAlreadyExists) {
      Write-Host "    ${importLabel}: Dataset ja existente" -ForegroundColor DarkGray
    }
    elseif ($entry.Key -eq "Workflow") {
      Write-Host "    Workflow:               nao executado" -ForegroundColor DarkGray
    }
  }

  $label = if ($Failure) { "Total ate a falha:" } else { "Total do documento:" }
  $color = if ($Failure) { "Yellow" } else { "Gray" }
  Write-Host ("    {0,-22} {1,8:N2} s" -f $label, $Total.TotalSeconds) -ForegroundColor $color
  Write-Host ""
}

function Test-DcaApproverFieldsBlocked {
  return (
    $script:TeamcenterEnvironment -eq "Processo" -and
    ([string]$env:DCA_BLOCK_APPROVER_IN_PROCESS).Trim() -match '^(?i:1|true|sim|yes)$'
  )
}

# ============================================================
# FLUXO PRINCIPAL
# ============================================================
function Invoke-DcaMain {

  try {
    [void](Test-DcaStartupConfiguration)
  }
  catch {
    throw "Falha na validacao da configuracao antes do inicio: $($_.Exception.Message)"
  }

  # Coordena o fluxo completo da execucao.
  #
  # As operacoes especificas permanecem nos modulos da pasta
  # functions. Esta funcao controla apenas a sequencia geral:
  # pesquisa, preparacao, confirmacao, importacao e resumo.

  # ============================================================
  # VALIDAR OS MODOS DE EXECUCAO
  # ============================================================

  if (
    -not [string]::IsNullOrWhiteSpace(
      $RetryReport
    ) -and
    -not [string]::IsNullOrWhiteSpace(
      $SourceCode
    )
  ) {

    throw (
      "Use -SourceCode ou -RetryReport. Os dois parametros nao " +
      "podem ser utilizados na mesma execucao."
    )
  }

  if (
    $Preview -and
    -not [string]::IsNullOrWhiteSpace(
      $RetryReport
    )
  ) {

    throw (
      "-RetryReport nao pode ser utilizado com -Preview."
    )
  }

  if ($ExportExcel -and ($Preview -or -not [string]::IsNullOrWhiteSpace($RetryReport))) {
    throw "-ExportExcel nao pode ser combinado com -Preview ou -RetryReport."
  }

  if (
    $XXREDimensionalOnly -and
    (
      $OriginalTifOnly -or
      $RecoverData -or
      $ExportExcel -or
      -not [string]::IsNullOrWhiteSpace($RetryReport)
    )
  ) {
    throw "-XXREDimensionalOnly nao pode ser combinado com -OriginalTifOnly, -RecoverData, -ExportExcel ou -RetryReport."
  }

  if ($XXREDimensionalOnly) {
    Write-Info "Modo de pesquisa por codigo restrito a FP - XXRE Dimensional."
  }

  if ($OriginalTifOnly) {
    if (
      $RecoverData -or
      $ExportExcel -or
      -not [string]::IsNullOrWhiteSpace($RetryReport)
    ) {
      throw "-OriginalTifOnly nao pode ser combinado com -RecoverData, -ExportExcel ou -RetryReport."
    }

    if ([string]::IsNullOrWhiteSpace(([string]$env:DCA_TC_ORIGINAL_TIF_TOOL).Trim())) {
      throw "Configure DCA_TC_ORIGINAL_TIF_TOOL no arquivo .env antes de importar TIF."
    }
    if ([string]::IsNullOrWhiteSpace(([string]$env:DCA_TC_ORIGINAL_TIF_REFERENCE).Trim())) {
      throw "Configure DCA_TC_ORIGINAL_TIF_REFERENCE no arquivo .env antes de importar TIF."
    }

    Write-Info "Modo TIF de Desenhos Originais ativado (Dataset type: TIF)."
  }

  # ============================================================
  # VALIDAR O MODO RECOVER DATA
  # ============================================================
  if ($RecoverData) {
    if (
      $Preview -or
      $ExportExcel -or
      $RecoverExisting -or
      -not [string]::IsNullOrWhiteSpace($RetryReport)
    ) {
      throw (
        "-RecoverData nao pode ser combinado com " +
        "-Preview, -ExportExcel, -RecoverExisting ou -RetryReport."
      )
    }

    Write-Info "Modo RecoverData ativado."
    Write-Info "Somente aprovador e data serao atualizados."
  }

  $retryMode =
  -not [string]::IsNullOrWhiteSpace(
    $RetryReport
  )

  # ============================================================
  # REPETIR A PESQUISA ATE ENCONTRAR DOCUMENTOS
  # ============================================================
  #
  # Quando uma pesquisa interativa nao retornar documentos, o
  # usuario pode informar outro termo sem reiniciar a aplicacao.
  $searchCompleted =
  $false

  while (-not $searchCompleted) {

    # ============================================================
    # 1. RECEBER E VALIDAR A PESQUISA
    # ============================================================
    if (-not $retryMode) {
      $searchTitle = if ($XXREDimensionalOnly) {
        "Informe os codigos XXRE Dimensional"
      }
      else {
        "Informe o que deseja pesquisar"
      }

      Write-Section `
        -Title $searchTitle `
        -NoLeadingBlank
    }
    else {

      Write-Section `
        -Title "Reprocessar falhas do relatorio" `
        -NoLeadingBlank
    }

    if (-not $retryMode) {
      $rootPath =
      [string]$SearchRoot

      if (
        [string]::IsNullOrWhiteSpace(
          $rootPath
        )
      ) {

        throw (
          "DCA_ROOT ou o parametro -SearchRoot deve ser configurado."
        )
      }

      if (-not (
          Test-Path `
            -LiteralPath $rootPath `
            -PathType Container
      )) {

        throw (
          "A raiz de pesquisa nao foi encontrada: " +
          "'$rootPath'."
        )
      }

      $searchInput =
      [string]$SourceCode

      if (
        [string]::IsNullOrWhiteSpace(
          $searchInput
        )
      ) {
        if ($RecoverData) {
          $searchInput =
          Read-Host (
            "Digite os codigos dos itens a pesquisar, separados por virgula"
          )
        }
        else {
          $searchPrompt = if ($XXREDimensionalOnly) {
            "Digite os codigos XXRE Dimensional separados por virgula"
          }
          else {
            "Digite codigos separados por virgula; " +
            "use \NomeCompleto para importar uma pasta ou " +
            "\\NomeCompleto para escolher os itens"
          }

          $searchInput = Read-Host $searchPrompt
        }
      }

      if (
        [string]::IsNullOrWhiteSpace(
          $searchInput
        )
      ) {

        throw "Nenhum codigo de pesquisa foi informado."
      }

      $requestedCodes =
      @(
        Get-DcaSearchCodeList `
          -InputText $searchInput
      )

      if ($RecoverData) {
        Write-Info "Busca RecoverData: desenhos originais nas pastas ELEB e HAMILTON."
      }
      else {
        Write-Host ""

        Write-Host (
          "  Codigo(s) informado(s): " +
          $requestedCodes.Count
        ) -ForegroundColor Gray
      }
    }

    # ============================================================
    # 2. PESQUISAR E SELECIONAR OS DOCUMENTOS
    # ============================================================

    $selectedDocuments =
    [System.Collections.Generic.List[object]]::new()

    # Quando -RetryReport for utilizado, os documentos sao
    # reconstruidos diretamente das falhas registradas no CSV.
    if ($retryMode) {

      $retryRows =
      @(
        Import-DcaRetryReport `
          -FilePath $RetryReport
      )

      foreach ($retryRow in $retryRows) {
        $selectedDocuments.Add((New-DcaRetrySelectedDocument -RetryRow $retryRow))
      }
    }

    if (-not $retryMode) {

      # Impede que o mesmo documento seja adicionado mais de uma vez
      # quando pesquisas diferentes retornarem o mesmo caminho.
      $selectedDocumentPaths =
      [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
      )
      for (
        $searchIndex = 0
        $searchIndex -lt $requestedCodes.Count
        $searchIndex++
      ) {

        $currentSearchCode =
        [string]$requestedCodes[$searchIndex]

        $searchResolved = $false

        # Repete a pesquisa SOMENTE deste item ate encontrar algum
        # documento ou o usuario pular para o proximo (Enter vazio).
        while (-not $searchResolved) {

          Write-Host ""

          if ($RecoverData) {
            Write-Host "Pesquisando o item '$currentSearchCode' nas pastas ELEB e HAMILTON..." -ForegroundColor Cyan
          }
          else {
            Write-Host (
              "Preparando pesquisa " +
              "[$($searchIndex + 1)/$($requestedCodes.Count)]: " +
              "$currentSearchCode"
            ) -ForegroundColor Cyan
          }

          $selectedPdfs = @()

          try {
            $folderSearchMode =
            Get-DcaFolderSearchMode `
              -SearchText $currentSearchCode

            if ($XXREDimensionalOnly -and $folderSearchMode.IsFolderSearch) {
              throw "Informe codigos; o modo XXRE Dimensional nao aceita pesquisa por pasta."
            }

            if ($folderSearchMode.IsFolderSearch) {

              $selectedPdfs =
              @(
                Select-DcaPdfsByFolder `
                  -FolderPath $rootPath `
                  -FolderSearch $currentSearchCode `
                  -ListFolderItems:($folderSearchMode.ListFolderItems -and -not $ExportExcel -and -not $RecoverData) `
                  -ExportAll:$ExportExcel `
                  -RecoverData:$RecoverData `
                  -OriginalTifOnly:$OriginalTifOnly
              )
            }
            else {

              $searchOutputs =
              @(
                Select-DcaPdfByCode `
                  -FolderPath $rootPath `
                  -Code $currentSearchCode `
                  -PreviouslySelectedPaths $selectedDocumentPaths `
                  -ExportAll:$ExportExcel `
                  -RecoverData:$RecoverData `
                  -OriginalTifOnly:$OriginalTifOnly `
                  -XXREDimensionalOnly:$XXREDimensionalOnly
              )

              $selectedPdfs =
              @(
                $searchOutputs |
                  Where-Object {
                  if ($null -eq $_) { return $false }

                  if (
                    -not $_.PSObject.Properties["File"] -or
                    $null -eq $_.File
                  ) {
                    return $false
                  }

                  -not [string]::IsNullOrWhiteSpace(
                    ([string]$_.File.FullName).Trim()
                  )
                }
              )

              Invoke-DcaDetail {
                Write-Host (
                  "  Saidas totais da pesquisa: " +
                  $searchOutputs.Count
                ) -ForegroundColor DarkGray

                Write-Host (
                  "  Documentos validos da pesquisa: " +
                  $selectedPdfs.Count
                ) -ForegroundColor DarkGray
              }
            }
          }
          catch {
            if ($ExportExcel) {
              throw "Falha na pesquisa '$currentSearchCode': $($_.Exception.Message)"
            }

            Write-Warn (
              "Falha na pesquisa '$currentSearchCode': " +
              $_.Exception.Message
            )

            $selectedPdfs = @()
          }

          # Nada encontrado ou nada selecionado: avisa em destaque e
          # pede outra pesquisa apenas para este item.
          if ($selectedPdfs.Count -eq 0) {

            Write-Host ""

            Write-Host (
              "  NADA FOI ENCONTRADO para '$currentSearchCode'. "
            ) -ForegroundColor White -BackgroundColor Red

            Write-Host ""

            if ($ExportExcel) {
              $searchResolved = $true
              continue
            }

            if ($RecoverData) {
              $searchResolved = $true
              continue
            }

            $retrySearchText =
            Read-Host (
              "Digite outra pesquisa para este item " +
              "ou pressione Enter para seguir para o proximo"
            )

            if ([string]::IsNullOrWhiteSpace($retrySearchText)) {
              # Enter vazio: segue para o proximo item da lista.
              $searchResolved = $true
            }
            else {
              $currentSearchCode = $retrySearchText.Trim()
            }

            continue
          }

          foreach ($selectedPdf in $selectedPdfs) {

            if ($null -eq $selectedPdf) {
              continue
            }

            $selectedPath =
            [string]$selectedPdf.File.FullName

            if ([string]::IsNullOrWhiteSpace($selectedPath)) {
              Write-Warn "O resultado selecionado nao possui caminho."
              continue
            }

            if (-not $selectedDocumentPaths.Add($selectedPath)) {

              Write-Warn (
                "O documento ja foi adicionado ao lote e sera ignorado: " +
                $selectedPath
              )

              continue
            }

            $selectedDocuments.Add(
              [PSCustomObject]@{
                SelectedPdf = $selectedPdf
              }
            )
          }

          $searchResolved = $true
        }
      }
    }

    if ($ExportExcel) {
      $approvalRows = [System.Collections.Generic.List[object]]::new()

      foreach ($selection in $selectedDocuments) {
        $selectedPdf = $selection.SelectedPdf
        $documentType = [string]$selectedPdf.DocumentType

        $approver = ""
        $approvalDate = ""

        if ($documentType -notin @("DatasetOnly", "XXDA", "XXRE")) {
          $approverEnvName = if ($documentType -eq "NDT") {
            "DCA_PDM_VAR_NDT_APPROVER"
          }
          elseif ($documentType -eq "Original") {
            "DCA_PDM_VAR_ORIGINAL_APPROVER"
          }
          else {
            "DCA_PDM_VAR_PROCESS_APPROVER"
          }

          $approvalDateEnvName = if ($documentType -eq "NDT") {
            "DCA_PDM_VAR_NDT_APPROVAL_DATE"
          }
          elseif ($documentType -eq "Original") {
            "DCA_PDM_VAR_ORIGINAL_APPROVAL_DATE"
          }
          else {
            "DCA_PDM_VAR_PROCESS_APPROVAL_DATE"
          }

          $approverVariableNames = @(
            Split-DcaVariableNames -ConfiguredValue (
              [string][Environment]::GetEnvironmentVariable($approverEnvName)
            )
          )
          $approvalDateVariableNames = @(
            Split-DcaVariableNames -ConfiguredValue (
              [string][Environment]::GetEnvironmentVariable($approvalDateEnvName)
            )
          )

          if ($approverVariableNames.Count -gt 0) {
            $approver = [string](Get-DcaPdmVariableValue `
              -Entry $selectedPdf.File `
              -VariableNames $approverVariableNames)
          }
          if ($approvalDateVariableNames.Count -gt 0) {
            $approvalDate = [string](Get-DcaPdmVariableValue `
              -Entry $selectedPdf.File `
              -VariableNames $approvalDateVariableNames)
          }
        }

        $approvalRows.Add([PSCustomObject]@{
            ItemId = ([string]$selectedPdf.SourceCode).Trim()
            PdmApprover = $approver.Trim()
            PdmApprovalDate = $approvalDate.Trim()
        })
      }

      $reportFolder = Join-Path `
        -Path ([string]$env:DCA_TEMP_FOLDER).Trim() `
        -ChildPath "reports"
      $exportPath = Join-Path `
        -Path $reportFolder `
        -ChildPath ("DCAtoPLM_Aprovadores_{0}.xlsx" -f (Get-Date -Format "yyyyMMdd_HHmmss_fff"))

      if ($approvalRows.Count -eq 0) {
        Write-Warn "Nenhum item foi encontrado; a planilha tera somente os cabecalhos."
      }

      $sortedRows = @(
        $approvalRows | Sort-Object {
          # Completa os numeros com zeros para 2 vir antes de 10
          [regex]::Replace($_.ItemId, '\d+', { param($m) $m.Value.PadLeft(20, '0') })
        }
      )

      Export-DcaApprovalExcel -Rows $sortedRows -FilePath $exportPath
      Write-Success "Planilha criada com $($approvalRows.Count) item(ns): $exportPath"
      return 0
    }

    # ==========================================================
    # VALIDAR O RESULTADO DA PESQUISA ATUAL
    # ==========================================================

    if ($selectedDocuments.Count -gt 0) {

      # Pelo menos um documento foi encontrado e selecionado.
      # Encerra o laco e continua a preparacao do lote.
      $searchCompleted =
      $true

      break
    }

    # O modo de reprocessamento nao possui uma pesquisa
    # interativa para repetir. Nesse caso, mantem a falha.
    if ($retryMode) {

      throw (
        "Nenhum documento valido foi carregado do relatorio " +
        "informado para nova tentativa."
      )
    }

    Write-AnimatedLine ""

    Write-Warn (
      "Nenhum documento foi encontrado ou selecionado para " +
      "a pesquisa informada."
    )

    if ($RecoverData) {
      Write-Warn "Nenhum desenho original foi encontrado nas pastas ELEB/HAMILTON. Nada foi alterado."
      return 0
    }

    Write-Host ""

    $newSearchInput =
    Read-Host (
      "Digite outra pesquisa ou pressione Enter para sair"
    )

    if (
      [string]::IsNullOrWhiteSpace(
        $newSearchInput
      )
    ) {

      Write-AnimatedLine ""

      Write-Warn (
        "Pesquisa encerrada pelo usuario. " +
        "Nenhuma alteracao foi realizada."
      )

      return 0
    }

    # Atualiza SourceCode para que a proxima repeticao utilize
    # diretamente o novo texto informado.
    $SourceCode =
    $newSearchInput.Trim()

    Write-AnimatedLine ""

    Write-Info (
      "Reiniciando a pesquisa..."
    )
  }

  # ============================================================
  # 3. NORMALIZAR OS DOCUMENTOS SELECIONADOS
  # ============================================================
  #
  # Consolida codigo, nome, revisao, tipo, estado e dados de
  # aprovacao antes da conexao com o Teamcenter.
  $preparedDocuments =
  [System.Collections.Generic.List[object]]::new()

  $obsoleteSkipped =
  [System.Collections.Generic.List[string]]::new()

  $aelSkipped =
  [System.Collections.Generic.List[string]]::new()

  for (
    $documentIndex = 0
    $documentIndex -lt $selectedDocuments.Count
    $documentIndex++
  ) {

    $selection =
    $selectedDocuments[$documentIndex]

    $selectedPdf =
    $selection.SelectedPdf

    $documentType =
    [string]$selectedPdf.DocumentType

    $itemCodeFromFile =
    [string]$selectedPdf.SourceCode

    $documentTitle =
    [string]$selectedPdf.DocumentTitle

    # XXDA e XXRE possuem nomes no formato:
    #   EDERE - 001 LOG BOOK DE CROMO E DESIDROGENACAO
    #
    # Para esses documentos:
    #   Codigo Teamcenter: EDERE - 001
    #   Descricao:         LOG BOOK DE CROMO E DESIDROGENACAO
    #
    # FP - XXRE Dimensional permanece com a regra atual.
    $selectedTypeDisplayName =
    ([string]$selectedPdf.TypeDisplayName).Trim()

    $selectedFilePath =
    ([string]$selectedPdf.File.FullName).Trim()

    $isXxdaDocument =
    (
      $selectedTypeDisplayName -ieq "XXDA - somente Dataset" -or
      (Test-DcaPathSegment -Path $selectedFilePath -Segment "XXDA")
    )

    $isXxreDocument =
    (
      $selectedTypeDisplayName -ieq "XXRE - somente Dataset" -or
      (Test-DcaPathSegment -Path $selectedFilePath -Segment "XXRE")
    )

    if ($isXxdaDocument -or $isXxreDocument) {

      $wordBaseName =
      ([string]$selectedPdf.File.BaseName).Trim()

      $wordNameForParsing =
      $wordBaseName -replace '^(?:Cópia de\s+)+', ''

      # Exemplo:
      # EDERE - 001 LOG BOOK... -> codigo EDERE - 001
      # DCA-DA-148 Certificacao... -> codigo DCA-DA-148
      # DCARE 01 CONTROLE... -> codigo DCARE-01
      #
      # O prefixo pode conter letras, numeros e segmentos com hifen.
      $wordHyphenPattern =
      '^(?<Code>[A-Z0-9]+(?:-[A-Z0-9]+)*)\s*-\s*(?<Number>\d+[A-Z0-9]*)(?:(?:\s*[-_\u2013\u2014]\s*|\s+[-\u2013\u2014]?\s*)(?<Title>.+))?$'

      $wordSpacePattern =
      '^(?<Code>[A-Z0-9]+(?:-[A-Z0-9]+)*)\s+(?<Number>\d+)(?:(?:\s*[-_\u2013\u2014]\s*|\s+[-\u2013\u2014]?\s*)(?<Title>.+))?$'

      $wordNameMatched =
      $wordNameForParsing -match $wordHyphenPattern

      if (-not $wordNameMatched) {
        $wordNameMatched =
        $wordNameForParsing -match $wordSpacePattern
      }

      if ($wordNameMatched) {

        $parsedWordNumber =
        $Matches["Number"].Trim()

        $parsedWordCode =
        (
          $Matches["Code"].Trim() +
          "-" +
          $parsedWordNumber
        ).ToUpperInvariant()

        $parsedWordTitle =
        ([string]$Matches["Title"]).Trim().TrimEnd('.', ' ')

        $itemCodeFromFile =
        $parsedWordCode

        if (
          -not [string]::IsNullOrWhiteSpace(
            $parsedWordTitle
          )
        ) {
          $documentTitle =
          $parsedWordTitle
        }
        elseif ($documentTitle.Trim() -ieq $parsedWordNumber) {
          $documentTitle = ""
        }

        Invoke-DcaDetail {
          Write-Host (
            "  Documento Word de XXDA/XXRE interpretado:"
          ) -ForegroundColor Cyan

          Write-Host (
            "    Arquivo:   '$wordBaseName'"
          ) -ForegroundColor DarkGray

          Write-Host (
            "    Codigo:    '$itemCodeFromFile'"
          ) -ForegroundColor DarkGray

          Write-Host (
            "    Descricao: '$documentTitle'"
          ) -ForegroundColor DarkGray
        }
      }
      else {
        Write-Warn (
          "Documento Word de XXDA/XXRE ignorado: nao foi possivel " +
          "identificar um codigo no nome '$wordBaseName'. " +
          "Formato esperado: PREFIXO - NUMERO DESCRICAO."
        )

        continue
      }
    }

    # Obsoleto, Cancelado e Corrigir no PDM nao sobem ao Teamcenter.
    $pdmStateText = ([string]$selectedPdf.PdmState).Trim()

    if (Test-DcaPdmStateBlocked -State $pdmStateText) {

      $obsoleteSkipped.Add(
        ([string]$selectedPdf.File.Name + "  [" + $pdmStateText + "]")
      )

      continue
    }

    # Itens AEL (pasta excluida) nao sobem ao Teamcenter.
    if (Test-DcaAelItem `
      -ItemCode $itemCodeFromFile `
      -FileName ([string]$selectedPdf.File.Name) `
      -FullPath ([string]$selectedPdf.File.FullName)) {

      $aelSkipped.Add([string]$selectedPdf.File.Name)

      continue
    }

    if (
      $documentType -eq "NormaExterna" -and
      -not $selectedPdf.CodeParsed
    ) {

      if ($selectedPdf.FolderImport) {

        Write-Warn (
          "Codigo nao reconhecido. Arquivo ignorado: " +
          "'$($selectedPdf.File.Name)'."
        )

        continue
      }

      Write-Warn (
        "Nao foi possivel extrair o codigo da norma de " +
        "'$($selectedPdf.File.BaseName)'."
      )

      $typedCode =
      Read-Host (
        "Digite o codigo da norma " +
        "(Enter usa o nome completo)"
      )

      if (
        -not [string]::IsNullOrWhiteSpace(
          $typedCode
        )
      ) {
        $itemCodeFromFile =
        $typedCode.Trim()
      }
    }

    # ==========================================================
    # LER O APROVADOR E A DATA DO CARTAO DO PDM
    # ==========================================================
    #
    # Os campos sao lidos somente para documentos de Processo.
    # No modo RetryReport, os valores sao recuperados do CSV.
    # Na execucao normal, os nomes das variaveis vem do .env.
    $approver =
    if (
      $retryMode -and
      $selectedPdf.PSObject.Properties["Approver"]
    ) {

      ([string]$selectedPdf.Approver).Trim()
    }
    else {

      $null
    }

    $approverEnvName =
    if ($documentType -eq "NDT") {
      "DCA_PDM_VAR_NDT_APPROVER"
    }
    elseif ($documentType -eq "Original") {
      "DCA_PDM_VAR_ORIGINAL_APPROVER"
    }
    else {
      "DCA_PDM_VAR_PROCESS_APPROVER"
    }

    $approvalDateEnvName =
    if ($documentType -eq "NDT") {
      "DCA_PDM_VAR_NDT_APPROVAL_DATE"
    }
    elseif ($documentType -eq "Original") {
      "DCA_PDM_VAR_ORIGINAL_APPROVAL_DATE"
    }
    else {
      "DCA_PDM_VAR_PROCESS_APPROVAL_DATE"
    }

    $approverEnvValue =
    [string][System.Environment]::GetEnvironmentVariable(
      $approverEnvName
    )

    $approvalDateEnvValue =
    [string][System.Environment]::GetEnvironmentVariable(
      $approvalDateEnvName
    )

    $approvalDate =
    if (
      $retryMode -and
      $selectedPdf.PSObject.Properties["ApprovalDate"]
    ) {

      ([string]$selectedPdf.ApprovalDate).Trim()
    }
    else {

      $null
    }

    if (
      $documentType -notin @("DatasetOnly", "XXDA", "XXRE") -and
      -not $retryMode
    ) {

      # ========================================================
      # A. LER O APROVADOR
      # ========================================================

      $approverVariableNames = ConvertTo-DcaVariableNames `
        -Value $approverEnvValue `
        -EnvironmentName $approverEnvName

      Invoke-DcaDetail {

        Write-Host (
          "  Campo de aprovador configurado: " +
          "'$approverEnvValue'"
        ) -ForegroundColor DarkGray

        Write-Host (
          "  Variaveis de aprovador testadas: " +
          ($approverVariableNames -join ", ")
        ) -ForegroundColor DarkGray
      }

      $approver =
      Get-DcaPdmVariableValue `
        -Entry $selectedPdf.File `
        -VariableNames $approverVariableNames

      $approver =
      ([string]$approver).Trim()

      # ========================================================
      # B. LER A DATA DE APROVACAO
      # ========================================================

      $approvalDateVariableNames = ConvertTo-DcaVariableNames `
        -Value $approvalDateEnvValue `
        -EnvironmentName $approvalDateEnvName

      Invoke-DcaDetail {

        Write-Host (
          "  Campo de data configurado: " +
          "'$approvalDateEnvValue'"
        ) -ForegroundColor DarkGray

        Write-Host (
          "  Variaveis de data testadas: " +
          ($approvalDateVariableNames -join ", ")
        ) -ForegroundColor DarkGray
      }

      $approvalDate =
      Get-DcaPdmVariableValue `
        -Entry $selectedPdf.File `
        -VariableNames $approvalDateVariableNames

      $approvalDate =
      ([string]$approvalDate).Trim()

      # ========================================================
      # C. APRESENTAR OS VALORES ENCONTRADOS
      # ========================================================

      Invoke-DcaDetail {

        if (
          [string]::IsNullOrWhiteSpace(
            $approver
          )
        ) {

          Write-Warn (
            "Aprovador nao encontrado no cartao do PDM para " +
            "'$itemCodeFromFile'."
          )
        }
        else {

          Write-Host (
            "  Aprovador do PDM: '$approver'"
          ) -ForegroundColor Cyan
        }

        if (
          [string]::IsNullOrWhiteSpace(
            $approvalDate
          )
        ) {

          Write-Warn (
            "Data da aprovacao nao encontrada no cartao do PDM " +
            "para '$itemCodeFromFile'."
          )
        }
        else {

          Write-Host (
            "  Data da aprovacao do PDM: '$approvalDate'"
          ) -ForegroundColor Cyan
        }
      }
    }

    # A revisao encontrada no cartao de dados ou no nome do arquivo
    # tem prioridade. A entrada manual ocorre somente quando nenhuma
    # revisao tiver sido identificada automaticamente.
    $clientRevision =
    [string]$selectedPdf.ClientRevision

    Write-Host ""
    Write-Host (
      "Preparando documento " +
      "[$($documentIndex + 1)/$($selectedDocuments.Count)]: " +
      "$itemCodeFromFile"
    ) -ForegroundColor Cyan

    if (
      [string]::IsNullOrWhiteSpace(
        $clientRevision
      )
    ) {

      if ($RecoverData) {
        Write-Warn (
          "Revisao nao encontrada no arquivo ou no cartao; " +
          "RecoverData ignorado para '$itemCodeFromFile'."
        )
        continue
      }
      elseif ($documentType -eq "NormaExterna") {

        Write-Warn (
          "A revisao da Norma Externa nao foi encontrada " +
          "no cartao de dados."
        )

        $clientRevision =
        Read-Host (
          "Digite a revisao da Norma Externa para " +
          "'$itemCodeFromFile' ou Enter para ignorar"
        )
      }

      elseif ($documentType -in @("XXDA", "XXRE")) {

        Write-Warn (
          "A revisao do documento Word nao foi encontrada " +
          "no cartao de dados."
        )

        $clientRevision =
        Read-Host (
          "Digite a revisao inicial para o novo Item " +
          "'$itemCodeFromFile' ou Enter para ignorar"
        )
      }
      elseif (
        $documentType -eq "DatasetOnly" -and
        ([string]$selectedPdf.TypeDisplayName).Trim() -like "XXRE Dimensional*"
      ) {

        Write-Warn (
          "A revisao do documento XXRE Dimensional nao foi encontrada " +
          "no nome do arquivo."
        )

        $clientRevision =
        Read-Host (
          "Digite a revisao existente no Teamcenter para " +
          "'$itemCodeFromFile' ou Enter para ignorar"
        )
      }
      elseif ($documentType -eq "DatasetOnly") {

        Write-Warn (
          "A revisao do documento dimensional nao foi encontrada " +
          "no cartao de dados."
        )

        $clientRevision =
        Read-Host (
          "Digite a revisao existente no Teamcenter para " +
          "'$itemCodeFromFile' ou Enter para ignorar"
        )
      }

      elseif ($documentType -eq "DatasetOnly") {

        Write-Warn (
          "A revisao do documento dimensional nao foi encontrada " +
          "no cartao de dados."
        )

        $clientRevision =
        Read-Host (
          "Digite a revisao existente no Teamcenter para " +
          "'$itemCodeFromFile' ou Enter para ignorar"
        )
      }
      else {

        Write-Warn (
          "Revisao nao encontrada no arquivo ou no cartao: " +
          "'$($selectedPdf.File.Name)'."
        )

        $revisionPrompt =
        switch ($documentType) {

          "Processo" {
            "Digite a revisao do Processo"
          }

          "NDT" {
            "Digite a revisao da Folha NDT"
          }

          default {
            "Digite a revisao do Desenho Original"
          }
        }

        $clientRevision =
        Read-Host (
          "$revisionPrompt para '$itemCodeFromFile' " +
          "ou Enter para ignorar"
        )
      }

      if (
        [string]::IsNullOrWhiteSpace(
          $clientRevision
        )
      ) {

        Write-Warn (
          "Arquivo ignorado: '$($selectedPdf.File.Name)'."
        )

        continue
      }
    }

    $clientRevision =
    $clientRevision.Trim().ToUpperInvariant()

    # ==========================================================
    # LOCALIZAR O PDF CORRESPONDENTE DA FOLHA NDT
    # ==========================================================
    #
    # Para NDT, o resultado selecionado inicialmente e o desenho
    # SLDDRW localizado em Folhas NDT.
    #
    # O Dataset deve utilizar o PDF correspondente localizado na
    # pasta paralela Folhas NDT PDF.

    $ndtDrawingEntry =
    $null

    $ndtPdfEntry =
    $null

    $ndtSheetType =
    $null

    if ($documentType -eq "NDT") {

      $ndtFileResolution =
      Resolve-DcaNdtSelectedFiles `
        -SelectedDocument $selectedPdf `
        -ItemCode $itemCodeFromFile `
        -ClientRevision $clientRevision

      $selectedPdf =
      $ndtFileResolution.SelectedDocument

      $ndtDrawingEntry =
      $ndtFileResolution.DrawingEntry

      $ndtPdfEntry =
      $ndtFileResolution.PdfEntry

      $ndtSheetType =
      [string]$ndtFileResolution.SheetType
    }

    # A descricao obtida do cartao de dados tem prioridade sobre o
    # parametro -ItemName. Quando nenhuma descricao estiver disponivel,
    # o fluxo solicita um nome ou utiliza o codigo em importacoes por pasta.
    $itemNameText =
    [string]$ItemName

    if (
      -not [string]::IsNullOrWhiteSpace(
        $documentTitle
      )
    ) {

      $itemNameText =
      $documentTitle.Trim()
    }

    if (
      [string]::IsNullOrWhiteSpace(
        $itemNameText
      )
    ) {

      if ($RecoverData) {
        $itemNameText = $itemCodeFromFile
      }
      elseif ($selectedPdf.FolderImport) {

        # Em importacoes por pasta nao ha interacao individual.
        # Se o cartao nao possuir descricao, o codigo evita que todo
        # o lote seja interrompido por falta de nome.
        $itemNameText =
        $itemCodeFromFile

        Invoke-DcaDetail {

          Write-Warn (
            "Titulo nao encontrado para '$itemCodeFromFile'. " +
            "O codigo sera usado como nome."
          )
        }
      }
      else {

        $itemNameText =
        Read-Host (
          "Digite o nome do item '$itemCodeFromFile' " +
          "(obrigatorio)"
        )
      }
    }

    if (
      [string]::IsNullOrWhiteSpace(
        $itemNameText
      )
    ) {

      Write-Warn (
        "Nome nao informado para '$itemCodeFromFile'. " +
        "O documento sera ignorado."
      )

      continue
    }

    $preparedDocuments.Add(
      [PSCustomObject]@{
        SelectedPdf = $selectedPdf
        NdtDrawingFile = $ndtDrawingEntry
        NdtPdfFile = $ndtPdfEntry
        NdtSheetType = [string]$ndtSheetType
        ItemCode = $itemCodeFromFile
        ItemName = $itemNameText.Trim()
        ClientRevision = $clientRevision
        DocumentType = $documentType
        TeamcenterDocumentType =
        if (
          $documentType -eq "DatasetOnly" -and
          ([string]$selectedPdf.TypeDisplayName).Trim() -like "XXRE Dimensional*"
        ) {
          "Processo"
        }
        else {
          $documentType
        }
        DisplayType = $selectedPdf.TypeDisplayName
        PdmState = [string]$selectedPdf.PdmState
        Approver = [string]$approver
        ApprovalDate = [string]$approvalDate
        TeamcenterItem = $selectedPdf.TeamcenterItem
        TeamcenterRevision = $selectedPdf.TeamcenterRevision
        RequestedMode =
        if ($RecoverData) {
          "RecoverData"
        }
        elseif (
          $selectedPdf.PSObject.Properties["RetryMode"] -and
          -not [string]::IsNullOrWhiteSpace(
            [string]$selectedPdf.RetryMode
          )
        ) {

          [string]$selectedPdf.RetryMode
        }
        elseif ($documentType -eq "DatasetOnly") {

          "DatasetOnly"
        }
        else {

          "CreateItem"
        }

        PreviousError =
        if (
          $selectedPdf.PSObject.Properties["PreviousError"]
        ) {
          [string]$selectedPdf.PreviousError
        }
        else {
          $null
        }
      }
    )
  }

  if ($obsoleteSkipped.Count -gt 0) {

    Write-Host ""

    Write-Warn (
      "Obsoletos/Cancelados/Corrigir no PDM ignorados ($($obsoleteSkipped.Count)); " +
      "nao serao enviados ao Teamcenter:"
    )

    foreach ($skippedName in $obsoleteSkipped) {
      Write-Host "    $skippedName" -ForegroundColor DarkGray
    }
  }

  if ($aelSkipped.Count -gt 0) {

    Write-Host ""

    Write-Warn (
      "Itens AEL ignorados ($($aelSkipped.Count)); " +
      "nao serao enviados ao Teamcenter:"
    )

    foreach ($skippedName in $aelSkipped) {
      Write-Host "    $skippedName" -ForegroundColor DarkGray
    }
  }

  if ($preparedDocuments.Count -eq 0) {

    if ($RecoverData) {
      Write-Warn "Nenhum desenho ELEB/HAMILTON com revisao identificada ficou pronto para RecoverData. Nada foi alterado."
      return 0
    }

    if ($obsoleteSkipped.Count -gt 0 -or $aelSkipped.Count -gt 0) {

      Write-Warn (
        "Todos os documentos foram ignorados (Obsoletos/Cancelados/Corrigir/AEL). " +
        "Nada foi enviado ao Teamcenter."
      )

      return 0
    }

    throw "Nenhum documento ficou pronto para importacao."
  }

  # ============================================================
  # 4. APRESENTAR O RESUMO DO LOTE
  # ============================================================
  Write-Section -Title "Resumo do lote"

  $totalPrepared =
  $preparedDocuments.Count

  $datasetOnlyPrepared =
  @(
    $preparedDocuments |
      Where-Object {
      $_.DocumentType -eq "DatasetOnly"
    }
  ).Count

  $approvedPrepared =
  @(
    $preparedDocuments |
      Where-Object {
      $_.PdmState -in @("Aprovado", "Verificado")
    }
  ).Count

  $withoutWorkflowPrepared =
  @(
    $preparedDocuments |
      Where-Object {
      $_.DocumentType -ne "DatasetOnly" -and
      $_.PdmState -notin @("Aprovado", "Verificado", "Obsoleto")
    }
  ).Count

  Write-Host ""
  Write-Host (
    "  Documentos preparados: $totalPrepared"
  ) -ForegroundColor White

  Write-Host (
    "  Workflow de aprovacao: $approvedPrepared"
  ) -ForegroundColor Green

  Write-Host (
    "  Sem workflow:           $withoutWorkflowPrepared"
  ) -ForegroundColor Yellow

  Write-Host (
    "  Somente Dataset:        $datasetOnlyPrepared"
  ) -ForegroundColor Cyan

  if ($Details -or $totalPrepared -le 10) {

    Write-Host ""

    for (
      $index = 0
      $index -lt $preparedDocuments.Count
      $index++
    ) {

      $document =
      $preparedDocuments[$index]

      Write-Host (
        "  [{0}] {1} | {2} | {3}" -f
        ($index + 1),
        $document.ItemCode,
        $document.ClientRevision,
        $document.PdmState
      ) -ForegroundColor Gray
    }
  }
  else {

    Write-Host ""
    Write-Host (
      "  Lista individual ocultada para manter a tela limpa."
    ) -ForegroundColor DarkGray

    Write-Host (
      "  Execute com -Details para mostrar todos os documentos."
    ) -ForegroundColor DarkGray
  }

  if (-not ($Details -or $totalPrepared -le 10)) {
    # A lista individual fica oculta no console, mas vai completa para o log.
    for ($index = 0; $index -lt $preparedDocuments.Count; $index++) {
      $document = $preparedDocuments[$index]
      Write-DcaLogLine (
        "  [{0}] {1} | {2} | {3}" -f
        ($index + 1), $document.ItemCode, $document.ClientRevision, $document.PdmState
      )
    }
  }

  if ($Preview) {

    Show-DcaImportPlan -Documents $preparedDocuments.ToArray()

    Write-AnimatedLine ""
    Write-Success "Preview apenas. Nada foi criado no Teamcenter."

    return 0
  }

  # ============================================================
  # RECOVER DATA - ATUALIZAR DADOS EXISTENTES
  # ============================================================
  if ($RecoverData) {

    $null = Connect-Teamcenter

    # ============================================================
    # CONFIRMACAO DO RECOVER DATA
    # ============================================================

    Write-Section -Title "Confirmacao RecoverData"

    Write-Host ""
    Write-Host " Ambiente: $script:TeamcenterEnvironment" -ForegroundColor Cyan
    Write-Host " Documentos selecionados: $($preparedDocuments.Count)" -ForegroundColor White

    Write-Warn (
      "O RecoverData atualizara as propriedades " +
      "gd5AprovadorPDM e gd5AprovadorPDMData " +
      "nas revisoes existentes do Teamcenter e limpara os campos " +
      "que estiverem vazios no PDM."
    )

    if ($script:TeamcenterEnvironment -eq "Processo") {

      Write-Host ""
      Write-Host (
        " ATENCAO: TEAMCENTER DE PROCESSO"
      ) -ForegroundColor White -BackgroundColor Red

      if (Test-DcaApproverFieldsBlocked) {
        throw (
          "RecoverData bloqueado: " +
          "DCA_BLOCK_APPROVER_IN_PROCESS esta ativo. " +
          "Nenhuma propriedade foi alterada."
        )
      }
    }

    Write-Host ""
    $confirmation = Read-Host (
      "Digite RECOVER para confirmar a atualizacao"
    )

    if ($confirmation.Trim() -cne "RECOVER") {

      Write-Warn "RecoverData cancelado. Nenhuma alteracao realizada."
      return 0
    }

    Write-Success "Atualizacao autorizada."

    $updatedCount = 0
    $failedCount = 0
    $skippedCount = 0

    foreach ($document in $preparedDocuments) {

      Write-Info "RecoverData: $($document.ItemCode)"

      try {
        if ($document.DocumentType -in @("DatasetOnly", "XXDA", "XXRE")) {
          $skippedCount++
          continue
        }

        $config = Get-DcaTypeConfiguration `
          -DocumentType $document.DocumentType `
          -ClientRevision $document.ClientRevision `
          -TeamcenterEnvironment $script:TeamcenterEnvironment `
          -DocumentKey $document.ItemCode

        $itemCode = Get-DcaTeamcenterItemCode `
          -ItemCode $document.ItemCode `
          -DocumentType $document.DocumentType

        $lookup = Find-DcaTeamcenterItemRevision `
          -ItemCode $itemCode `
          -ExpectedRevision $config.TeamcenterRevisionId `
          -ExpectedRevisionType $config.RevisionType

        if ($lookup.Status -ne "Sim" -or
          $null -eq $lookup.Revision) {

          throw "Item ou revisao nao encontrado: $itemCode/$($config.TeamcenterRevisionId)"
        }

        $updated = Set-DcaRecoverApprovalData `
          -Revision $lookup.Revision `
          -ItemCode $itemCode `
          -Approver $document.Approver `
          -ApprovalDate $document.ApprovalDate

        if ($updated) {
          $updatedCount++
        }
        else {
          $skippedCount++
        }
      }
      catch {
        $failedCount++
        Write-Failure "$($document.ItemCode): $($_.Exception.Message)"
      }
    }

    Write-Section -Title "Resumo RecoverData"

    Write-Host " Atualizados: $updatedCount" -ForegroundColor Green
    Write-Host " Ignorados: $skippedCount" -ForegroundColor Yellow
    Write-Host " Falharam: $failedCount" -ForegroundColor Red

    if ($failedCount -gt 0) {
      return 1
    }

    return 0
  }

  # ============================================================
  # 5. CONECTAR E VALIDAR OS DESTINOS EXISTENTES
  # ============================================================

  # Documentos DatasetOnly e RecoverExisting precisam localizar
  # antecipadamente o Item e a revisao de destino.
  #
  # Documentos CreateItem criam um novo Item durante a execucao.
  $null =
  Connect-Teamcenter

  # Consulta somente os documentos que adicionam Dataset em uma
  # revisao existente. Isso evita consultar centenas de Items antes
  # que o usuario selecione os documentos desejados.
  foreach ($document in $preparedDocuments) {

    # Consulta o destino existente somente quando o fluxo precisa
    # reutilizar um Item ou uma revisao do Teamcenter.
    #
    # Na criacao normal, a consulta e ignorada para impedir que um
    # Item de outro tipo, mas com o mesmo codigo, bloqueie o fluxo
    # por possuir uma revisao diferente.
    $shouldLookupExistingDestination =
    (
      $document.DocumentType -eq "DatasetOnly" -or
      $document.RequestedMode -eq "RecoverExisting" -or
      $RecoverExisting -or
      $OriginalTifOnly
    )

    if (-not $shouldLookupExistingDestination) {

      $document.RequestedMode =
      "CreateItem"

      continue
    }

    # ==========================================================
    # A. DETERMINAR A REVISAO ESPERADA NO TEAMCENTER
    # ==========================================================
    #
    # ClientRevision representa a revisao documental do PDF.
    # Para Norma Externa, ela tambem e usada como item_revision_id.
    $expectedRevisionType = ""
    $lookupTypeConfiguration = $null

    $expectedTeamcenterRevision =
    [string]$document.ClientRevision

    if ($document.TeamcenterDocumentType -ne "DatasetOnly") {

      try {
        $lookupTypeConfiguration =
        Get-DcaTypeConfiguration `
          -DocumentType $document.TeamcenterDocumentType `
          -ClientRevision $document.ClientRevision `
          -TeamcenterEnvironment $script:TeamcenterEnvironment `
          -DocumentKey $document.ItemCode
      }
      catch {
        Write-Warn "$($document.ItemCode): $($_.Exception.Message)"
        Add-Member -InputObject $document -NotePropertyName "TeamcenterStatus" -NotePropertyValue "Revisao invalida" -Force
        continue
      }

      if ($null -ne $lookupTypeConfiguration) {

        $expectedRevisionType =
        ([string]$lookupTypeConfiguration.RevisionType).Trim()

        if (
          -not [string]::IsNullOrWhiteSpace(
            [string]$lookupTypeConfiguration.TeamcenterRevisionId
          )
        ) {

          $expectedTeamcenterRevision =
          [string]$lookupTypeConfiguration.TeamcenterRevisionId
        }
      }
    }

    $expectedTeamcenterRevision =
    $expectedTeamcenterRevision.Trim().ToUpperInvariant()

    if (
      [string]::IsNullOrWhiteSpace(
        $expectedTeamcenterRevision
      )
    ) {

      throw (
        "A revisao esperada no Teamcenter ficou vazia para " +
        "'$($document.ItemCode)'."
      )
    }

    Add-Member `
      -InputObject $document `
      -NotePropertyName "ExpectedTeamcenterRevision" `
      -NotePropertyValue $expectedTeamcenterRevision `
      -Force

    $teamcenterItemCode = Get-DcaTeamcenterItemCode `
      -ItemCode $document.ItemCode `
      -DocumentType $document.TeamcenterDocumentType

    Add-Member `
      -InputObject $document `
      -NotePropertyName "TeamcenterItemCode" `
      -NotePropertyValue $teamcenterItemCode `
      -Force

    Write-Info (
      "Consultando no Teamcenter: " +
      "$teamcenterItemCode, revisao " +
      "$expectedTeamcenterRevision"
    )

    Invoke-DcaDetail {

      Write-Info (
        "Revisao documental do PDF: " +
        "'$($document.ClientRevision)'"
      )

      Write-Info (
        "Revisao esperada no Teamcenter: " +
        "'$expectedTeamcenterRevision'"
      )
    }

    $lookupResult =
    Find-DcaTeamcenterItemRevision `
      -ItemCode $teamcenterItemCode `
      -ExpectedRevision $expectedTeamcenterRevision `
      -ExpectedRevisionType $expectedRevisionType `
      -SearchRevisionHistory:(
      ([string]$document.DisplayType).Trim() -like "XXRE Dimensional*"
    )

    Write-Info (
      "Resultado da consulta: " +
      "status='$($lookupResult.Status)', " +
      "revisao esperada='$($lookupResult.ExpectedRevision)', " +
      "revisao encontrada='$($lookupResult.FoundRevision)'."
    )

    if (
      -not [string]::IsNullOrWhiteSpace(
        [string]$lookupResult.ErrorMessage
      )
    ) {

      Write-Warn (
        "Detalhe da consulta: " +
        $lookupResult.ErrorMessage
      )
    }

    Add-Member `
      -InputObject $document `
      -NotePropertyName "TeamcenterStatus" `
      -NotePropertyValue ([string]$lookupResult.Status) `
      -Force

    $document.TeamcenterItem =
    $lookupResult.Item

    $document.TeamcenterRevision =
    $lookupResult.Revision

    if ($lookupResult.Status -eq "Sim") {

      # Item e revisao existem. DatasetOnly mantem seu fluxo
      # especifico; os demais tipos passam para recuperacao.
      if ($document.DocumentType -eq "DatasetOnly") {

        $document.RequestedMode =
        "DatasetOnly"
      }
      else {

        $document.RequestedMode =
        "RecoverExisting"
      }

      Write-Success (
        "Item e revisao existentes encontrados: " +
        "$teamcenterItemCode/" +
        "$($document.ExpectedTeamcenterRevision)"
      )
    }
    elseif (
      $document.DocumentType -ne "DatasetOnly" -and
      -not $lookupResult.ItemExists
    ) {

      # Nenhum Item foi encontrado. O fluxo pode criar o Item e
      # sua primeira revisao normalmente.
      $document.RequestedMode =
      "CreateItem"

      Write-Info (
        "Item existente nao localizado. O documento sera " +
        "processado com criacao normal."
      )
    }
    elseif ($lookupResult.ItemExists) {

      # O Item existe, mas a revisao esperada nao foi validada.
      # Mantem o modo de recuperacao para que a validacao anterior
      # a confirmacao bloqueie a operacao.
      $document.RequestedMode =
      "RecoverExisting"

      Write-Warn (
        "O Item '$($document.TeamcenterItemCode)' existe, mas a revisao " +
        "'$($document.ExpectedTeamcenterRevision)' nao foi validada."
      )

      if (
        -not [string]::IsNullOrWhiteSpace(
          [string]$lookupResult.FoundRevision
        )
      ) {

        Write-Warn (
          "Revisao encontrada no Teamcenter: " +
          "'$($lookupResult.FoundRevision)'."
        )
      }
    }
    else {

      Write-Warn (
        "Destino nao localizado para '$($document.TeamcenterItemCode)': " +
        $lookupResult.ErrorMessage
      )
    }
  }

  # Impede que o lote avance quando algum documento que depende
  # de destino existente nao possui Item e revisao devidamente
  # localizados no Teamcenter.
  $unavailableExistingDestinations =
  @(
    $preparedDocuments |
      Where-Object {
      $_.RequestedMode -in @(
        "DatasetOnly",
        "RecoverExisting"
      ) -and
      (
        $_.TeamcenterStatus -ne "Sim" -or
        $null -eq $_.TeamcenterRevision
      )
    }
  )

  foreach ($skipped in $unavailableExistingDestinations) {
    Write-Warn "IGNORADO: $($skipped.ItemCode) | rev $($skipped.ClientRevision) | $($skipped.TeamcenterStatus)"
    [void]$preparedDocuments.Remove($skipped)
  }

  if ($preparedDocuments.Count -eq 0) {
    Write-Warn "Nenhum documento com destino valido."
    return 0
  }

  # ============================================================
  # 6. VALIDACAO FINAL E CONFIRMACAO DO USUARIO
  # ============================================================

  # O plano e apresentado novamente depois da conexao para que o
  # usuario confira o ambiente real, os documentos e as operacoes
  # antes da unica confirmacao que permite alterar o Teamcenter.
  if (
    $script:TeamcenterEnvironment -eq "Processo"
  ) {

    Write-AnimatedLine ""

    Write-Warn (
      "ATENCAO: o processamento sera realizado no " +
      "Teamcenter de PROCESSO."
    )
  }

  Show-DcaImportPlan -Documents $preparedDocuments.ToArray()

  $datasetOnlyCount =
  @(
    $preparedDocuments |
      Where-Object {
      $_.RequestedMode -eq "DatasetOnly"
    }
  ).Count

  $recoverExistingCount =
  @(
    $preparedDocuments |
      Where-Object {
      $_.RequestedMode -eq "RecoverExisting"
    }
  ).Count

  $createItemCount =
  @(
    $preparedDocuments |
      Where-Object {
      $_.RequestedMode -eq "CreateItem"
    }
  ).Count

  Write-Section `
    -Title "Processar documentos no Teamcenter"

  Write-AnimatedLine ""

  Write-Warn (
    "Esta etapa vai processar $($preparedDocuments.Count) " +
    "documento(s) no Teamcenter: $createItemCount com criacao " +
    "de Item, $recoverExistingCount com recuperacao e " +
    "$datasetOnlyCount somente como Dataset."
  )

  # ============================================================
  # CONFERIR APROVADOR E DATA ANTES DA IMPORTACAO
  # ============================================================
  #
  # Os valores abaixo foram lidos do PDM para documentos de
  # Processo. Durante CreateItem, eles serao gravados nas
  # propriedades da revisao:
  #   gd5AprovadorPDM
  #   gd5AprovadorPDMData

  $processDocuments =
  @(
    $preparedDocuments |
      Where-Object {
      $_.DocumentType -notin @("DatasetOnly", "XXDA", "XXRE") -and
      $_.RequestedMode -eq "CreateItem"
    }
  )

  if ($processDocuments.Count -gt 0) {

    Write-AnimatedLine ""

    Write-Host (
      "  Conferencia dos dados de aprovacao:"
    ) -ForegroundColor Cyan

    Write-Host (
      "  " + ("-" * 68)
    ) -ForegroundColor DarkGray

    if (Test-DcaApproverFieldsBlocked) {
      Write-Warn (
        "Aprovador e data NAO serao gravados no Teamcenter de Processo " +
        "(DCA_BLOCK_APPROVER_IN_PROCESS ativo)."
      )
    }

    foreach ($processDocument in $processDocuments) {

      $approverDisplay =
      ([string]$processDocument.Approver).Trim()

      $approvalDateDisplay =
      ([string]$processDocument.ApprovalDate).Trim()

      if (
        [string]::IsNullOrWhiteSpace(
          $approverDisplay
        )
      ) {

        $approverDisplay =
        "<vazio>"
      }

      if (
        [string]::IsNullOrWhiteSpace(
          $approvalDateDisplay
        )
      ) {

        $approvalDateDisplay =
        "<vazia ou desmarcada>"
      }

      Write-Host (
        "  Codigo: $($processDocument.ItemCode)"
      ) -ForegroundColor White

      Invoke-DcaDetail {
        Write-Host (
          "    Operacao: $($processDocument.RequestedMode)"
        ) -ForegroundColor DarkGray
      }

      Write-Host (
        "    Aprovador PDM: '$approverDisplay'"
      ) -ForegroundColor Gray

      Write-Host (
        "    Data aprovacao: '$approvalDateDisplay'"
      ) -ForegroundColor Gray

      Invoke-DcaDetail {

        Write-Host (
          "    Destino TC: gd5AprovadorPDM / " +
          "gd5AprovadorPDMData"
        ) -ForegroundColor DarkGray
      }

      Write-Host ""
    }
  }

  # ============================================================
  # 7. EXECUCAO DO LOTE
  # ============================================================
  # Cada documento possui tratamento de erro independente.
  # Uma falha individual nao interrompe os documentos seguintes.

  $batchResults =
  [System.Collections.Generic.List[object]]::new()

  # Local de importacao de cada folha NDT, exibido no resumo final.
  $importLocations =
  [System.Collections.Generic.Dictionary[string, object]]::new()

  # Vinculos NDT -> Pasta NDT do Processo. Sao feitos depois do lote
  # para nao depender da ordem em que os documentos foram escolhidos.
  $pendingNdtLinks =
  [System.Collections.Generic.List[object]]::new()

  # Registra o inicio efetivo do processamento dos documentos.
  # Esse tempo nao inclui pesquisa, selecao, preparacao do plano
  # nem o tempo aguardando a confirmacao do usuario.
  $batchProcessingStartedAt =
  Get-Date

  for (
    $index = 0
    $index -lt $preparedDocuments.Count
    $index++
  ) {

    $document =
    $preparedDocuments[$index]

    # Registra o inicio do processamento individual para calcular
    # a duracao apresentada no relatorio CSV.
    $documentStartedAt =
    Get-Date

    # Tempos e estado do documento atual.
    $destinationStartedAt = $pdfPreparationStartedAt =
    $datasetLookupStartedAt = $pdfImportStartedAt =
    $workflowStartedAt = $null

    $destinationDuration = $pdfPreparationDuration =
    $datasetLookupDuration = $pdfImportDuration =
    $workflowDuration = $null

    $createdCode = $null
    $shouldCheckExistingDataset = $false
    [bool]$itemCreated = $false
    [bool]$pdfImported = $false
    [bool]$ndtDrawingImported = $false
    [bool]$workflowStarted = $false
    [bool]$datasetAlreadyExists = $false
    [bool]$pdfImportedThisRun = $false

    Write-AnimatedLine ""

    Write-Info (
      "Importando [$($index + 1)/$($preparedDocuments.Count)]: " +
      $document.ItemCode
    )

    # ==================================================
    # A. Localizar ou criar o destino no Teamcenter
    # ==================================================

    # DatasetOnly e RecoverExisting reutilizam um destino existente.
    # CreateItem cria um novo Item e sua primeira revisao.
    $destinationStartedAt =
    Get-Date

    try {

      $teamcenterItem =
      $null

      $teamcenterRevision =
      $null

      if (
        $document.RequestedMode -eq "DatasetOnly" -or
        $document.RequestedMode -eq "RecoverExisting"
      ) {

        # O Item e a revisao ja existem. O script utiliza os objetos
        # encontrados anteriormente, evita nova criacao e garante o
        # Dataset na revisao de destino.
        $createdCode = Get-DcaTeamcenterItemCode `
          -ItemCode $document.ItemCode `
          -DocumentType $document.TeamcenterDocumentType

        $teamcenterItem = Get-DcaBaseObject $document.TeamcenterItem
        $teamcenterRevision = Get-DcaBaseObject $document.TeamcenterRevision

        if (
          $document.TeamcenterStatus -ne "Sim" -or
          $null -eq $teamcenterRevision
        ) {
          $statusText = [string]$document.TeamcenterStatus
          if ([string]::IsNullOrWhiteSpace($statusText)) {
            $statusText = "nao informado"
          }

          throw (
            "O destino '$createdCode/$($document.ExpectedTeamcenterRevision)' " +
            "nao esta disponivel para receber o Dataset. " +
            "Status da consulta: '$statusText'."
          )
        }

        # Neste fluxo nenhum Item novo foi criado.
        $itemCreated =
        $false

        if ($document.RequestedMode -eq "RecoverExisting") {

          Write-Warn (
            "Recuperando o documento no Item existente: " +
            "$createdCode/" +
            "$($document.ExpectedTeamcenterRevision)"
          )
        }

        Write-Success (
          "Destino existente localizado: " +
          "$createdCode/" +
          "$($document.ExpectedTeamcenterRevision)"
        )
      }
      else {

        # No modo CreateItem, cria o Item e sua primeira revisao.

        # Antes de criar o Item, garante que o arquivo de origem pode
        # ser disponibilizado pelo PDM. Isso evita Items incompletos
        # quando GetFileCopy falhar.
        $prevalidatedSourceOutputs =
        @(
          Confirm-DcaLocalPdf `
            -Entry $document.SelectedPdf.File `
            -OriginalTifOnly:$OriginalTifOnly
        )

        [void] (
          Get-DcaValidFilePathFromOutput `
            -Outputs $prevalidatedSourceOutputs `
            -Operation "Pre-validacao do documento no PDM"
        )

        $approverToSend = [string]$document.Approver
        $approvalDateToSend = [string]$document.ApprovalDate

        if (Test-DcaApproverFieldsBlocked) {
          $approverToSend = ""
          $approvalDateToSend = ""
        }

        $teamcenterDestination =
        New-DcaTeamcenterItem `
          -SourceCode $document.ItemCode `
          -ItemName $document.ItemName `
          -ClientRevision $document.ClientRevision `
          -Approver $approverToSend `
          -ApprovalDate $approvalDateToSend `
          -DocumentType $document.DocumentType

        if ($null -eq $teamcenterDestination) {

          throw (
            "New-DcaTeamcenterItem nao retornou resultado " +
            "para '$($document.ItemCode)'."
          )
        }

        $createdCode =
        [string]$teamcenterDestination.Code

        if (
          [string]::IsNullOrWhiteSpace(
            $createdCode
          )
        ) {

          throw "O codigo criado nao foi retornado."
        }

        $teamcenterItem = Get-DcaBaseObject $teamcenterDestination.Item
        if ($null -eq $teamcenterItem) {
          throw "O Item criado nao foi retornado para '$createdCode'."
        }

        $teamcenterRevision = Get-DcaBaseObject $teamcenterDestination.Revision
        if ($null -eq $teamcenterRevision) {
          Write-Info "Localizando a revisao do item..."
          $teamcenterRevision = Get-DcaBaseObject (
            Get-TeamcenterRevision -Item $teamcenterItem
          )
        }

        if ($null -eq $teamcenterRevision) {
          throw "A revisao do Teamcenter nao foi encontrada para '$createdCode'."
        }

        $itemCreated =
        $true

        Write-Success (
          "Item criado: $createdCode"
        )

        # Guarda o Processo criado para o vinculo com a Pasta NDT. A saved
        # query pode devolver outro tipo de Item com o mesmo codigo.
        if ($document.DocumentType -ieq "Processo") {

          $script:DcaCreatedProcessRevisions[
          ([string]$document.ItemCode).Trim().ToUpperInvariant()
          ] = [PSCustomObject]@{
            Item = $teamcenterItem
            Revision = $teamcenterRevision
            ItemType = "DCA PROCESSO"
          }
        }

        # Quando um Processo for criado, procura Folhas NDT que ja
        # existiam no Teamcenter e vincula seus desenhos a Pasta NDT.
        # Isso cobre NDTs importados em execucoes anteriores.
        if ($document.DocumentType -ieq "Processo") {

          Write-Info (
            "Procurando Folhas NDT existentes para o Processo " +
            "'$($document.ItemCode)'..."
          )

          $existingNdtMatches =
          @(
            Find-DcaNdtRevisionsByCode `
              -ItemCode $document.ItemCode
          )

          if ($existingNdtMatches.Count -eq 0) {

            Invoke-DcaDetail {

              Write-Host (
                "  Nenhuma Folha NDT existente foi encontrada para " +
                "'$($document.ItemCode)'."
              ) -ForegroundColor DarkGray
            }
          }
          else {

            Write-Info (
              "Folhas NDT existentes encontradas: " +
              $existingNdtMatches.Count
            )

            foreach ($existingNdtMatch in $existingNdtMatches) {

              if ($null -eq $existingNdtMatch.Revision) {

                Write-Warn (
                  "Uma Folha NDT de '$($document.ItemCode)' foi encontrada, " +
                  "mas sua revisao nao foi retornada."
                )

                continue
              }

              $linkResult =
              Add-DcaNdtDrawingToProcessFolder `
                -NdtRevision $existingNdtMatch.Revision `
                -ProcessItemCode $document.ItemCode

              Show-DcaNdtLinkResult `
                -Result $linkResult `
                -ItemCode $document.ItemCode `
                -ProcessJustCreated
            }
          }
        }
      }

      # ==================================================
      # B. Validar a revisao de destino
      # ==================================================

      # A importacao do PDF e o workflow exigem um objeto de revisao
      # valido, incluindo tipos especializados derivados de ItemRevision.
      $revisionTypeName =
      $teamcenterRevision.GetType().FullName

      $isRevisionObject =
      $revisionTypeName -match
      '(?i)(ItemRevision|Revision)$'

      if (-not $isRevisionObject) {

        throw (
          "O objeto retornado nao e uma revisao valida. " +
          "Tipo recebido: '$revisionTypeName'."
        )
      }

      Invoke-DcaDetail {
        Write-Info "Revisao do Teamcenter localizada."
        $null = Show-DcaTeamcenterRevisionProperties -Revision $teamcenterRevision
        Write-Info "Tipo tecnico: $revisionTypeName"
      }

      $destinationDuration =
      (Get-Date) -
      $destinationStartedAt

      # ==================================================
      # C. Garantir que o PDF esteja no cache local
      # ==================================================
      $pdfPreparationStartedAt =
      Get-Date

      $fileKind = if ($OriginalTifOnly) { "TIF" } else { "PDF" }
      $localPdfOutputs = @(
        Confirm-DcaLocalPdf `
          -Entry $document.SelectedPdf.File `
          -OriginalTifOnly:$OriginalTifOnly
      )
      $localPdfPath = Get-DcaValidFilePathFromOutput `
        -Outputs $localPdfOutputs `
        -Operation "Confirm-DcaLocalPdf"

      Invoke-DcaDetail {
        Write-Info "$fileKind localizado no cache: $localPdfPath"
      }

      # ==================================================
      # D. Preparar uma copia local validada para o importador
      # ==================================================

      # O Importar GD recebe uma copia local independente do cache
      # do Vault. O arquivo e validado antes da chamada ao importador.
      $isWordDocument =
      ($document.DocumentType -in @("XXDA","XXRE")) -or
      ($document.DocumentType -eq "IT" -and
        [System.IO.Path]::GetExtension([string]$document.SelectedPdf.File.Name) -iin @(".doc",".docx"))
      $temporaryPdfOutputs =
      if ($OriginalTifOnly) {
        @(
          Copy-TifToTemporaryFolder `
            -SourceTifPath $localPdfPath `
            -ItemCode $createdCode
        )
      }
      elseif ($isWordDocument) {
        @(
          Copy-DcaWordToTemporaryFolder `
            -SourceWordPath $localPdfPath `
            -ItemCode $createdCode
        )
      }
      else {
        @(
          Copy-PdfToTemporaryFolder `
            -SourcePdfPath $localPdfPath `
            -ItemCode $createdCode
        )
      }

      $temporaryPdfPath = Get-DcaValidFilePathFromOutput `
        -Outputs $temporaryPdfOutputs `
        -Operation "Copia temporaria do documento"

      $temporaryPdfFile = Get-Item -LiteralPath $temporaryPdfPath -ErrorAction Stop
      if ($temporaryPdfFile.Length -le 0) {
        $fileKind = if ($OriginalTifOnly) { "TIF" } else { "PDF" }
        throw "O $fileKind temporario de '$createdCode' esta vazio."
      }

      Invoke-DcaDetail {
        Write-Info "$fileKind temporario: '$temporaryPdfPath' ($($temporaryPdfFile.Length) bytes)"
      }

      $pdfPreparationDuration =
      (Get-Date) -
      $pdfPreparationStartedAt

      # ==================================================
      # E. Importar o PDF na revisao
      # ==================================================
      # Define o identificador do Dataset enviado ao ImportarPDF.
      # DatasetOnly utiliza o codigo do Item existente. Os demais
      # documentos utilizam o codigo criado no Teamcenter.
      $datasetName =
      if ($document.DocumentType -eq "DatasetOnly") {

        [string]$document.ItemCode
      }
      else {

        [string]$createdCode
      }

      $datasetName =
      $datasetName.Trim()

      $isHsreDimensionalDataset = (
        $document.DocumentType -eq "DatasetOnly" -and
        ([string]$document.DisplayType).Trim() -like "XXRE Dimensional*"
      ) -or (
        $RecoverExisting -and
        $document.TeamcenterDocumentType -eq "Processo"
      )

      if ($isHsreDimensionalDataset) {
        $datasetName = $datasetName.TrimEnd([char[]]@(" ", "-"))
        $datasetRevisionLabel = ([string]$document.ClientRevision).Trim().ToUpperInvariant()
        if ([string]::IsNullOrWhiteSpace($datasetRevisionLabel)) {
          throw "A revisao do Dataset HSRE Dimensional ficou vazia."
        }
        $datasetName = "$datasetName $datasetRevisionLabel HSRE DIMENSIONAL"
      }

      if (
        [string]::IsNullOrWhiteSpace(
          $datasetName
        )
      ) {

        throw (
          "Nao foi possivel definir o nome do Dataset para " +
          "'$($document.ItemCode)'."
        )
      }

      # ==================================================
      # E.1. Verificar se o Dataset ja existe
      # ==================================================
      #
      # A verificacao e obrigatoria para destinos existentes.
      # Em Items criados nesta execucao, a revisao acabou de ser
      # criada e ainda nao deve possuir o Dataset.
      $shouldCheckExistingDataset =
      (
        $document.RequestedMode -eq "DatasetOnly" -or
        $document.RequestedMode -eq "RecoverExisting"
      )

      $datasetLookup =
      $null
      $repairExistingHsreDataset =
      $false

      if ($shouldCheckExistingDataset) {

        $datasetLookupStartedAt =
        Get-Date

        Write-Info (
          "Verificando se o Dataset ja existe na revisao..."
        )

        $datasetLookup =
        if ($OriginalTifOnly) {
          Test-DcaTeamcenterDatasetTypeExists `
            -Revision $teamcenterRevision `
            -DatasetType "TIF"
        }
        else {
          Test-DcaTeamcenterDatasetExists `
            -Revision $teamcenterRevision `
            -DatasetName $datasetName `
            -DatasetRevision $document.ClientRevision
        }

        $datasetLookupDuration =
        (Get-Date) -
        $datasetLookupStartedAt

        if ($null -eq $datasetLookup) {

          throw (
            "A verificacao do Dataset retornou NULL para " +
            "'$datasetName'."
          )
        }

        if ($datasetLookup.Exists -and $isHsreDimensionalDataset) {
          $repairExistingHsreDataset = -not (
            Test-DcaTeamcenterDatasetHasPdfReference `
              -Dataset $datasetLookup.Dataset
          )

          if ($repairExistingHsreDataset) {
            Write-Warn (
              "O Dataset HSRE Dimensional existe, mas nao possui " +
              "PDF_Reference. O arquivo sera carregado nele sem tocar " +
              "nos outros Datasets."
            )
          }
        }
      }

      # ==================================================
      # E.2. Importar somente quando o Dataset estiver ausente
      # ==================================================

      if (
        $null -ne $datasetLookup -and
        $datasetLookup.Exists -and
        -not $repairExistingHsreDataset
      ) {

        $datasetAlreadyExists =
        $true

        $pdfImported =
        $true

        $pdfImportedThisRun =
        $false

        Write-Warn (
          "O Dataset '$($datasetLookup.DatasetName)' ja existe na revisao " +
          "'$($document.ClientRevision)'. " +
          "A importacao nao sera repetida."
        )

        Invoke-DcaDetail {

          Write-Info (
            "Relacao do Dataset existente: " +
            $datasetLookup.Relation
          )

          Write-Info (
            "Tipo tecnico do Dataset existente: " +
            $datasetLookup.TypeName
          )
        }
      }
      else {

        $fileKind = if ($OriginalTifOnly) { "TIF" } else { "PDF" }
        Write-Info "Importando o $fileKind no Teamcenter..."

        Invoke-DcaDetail {
          Write-Info "Nome do Dataset: '$datasetName'"
          Write-Info "Revisao do Dataset: '$($document.ClientRevision)'"
        }

        Invoke-DcaDetail {
          Write-Info "Caminho enviado ao importador: '$temporaryPdfPath'"
        }

        $pdfImportStartedAt =
        Get-Date

        $isWordDocument = $document.DocumentType -in @("XXDA", "XXRE")

        $pdfImportResult =
        if ($OriginalTifOnly) {
          Import-DcaOriginalTif `
            -Revision $teamcenterRevision `
            -DatasetName $datasetName `
            -DatasetRevision $document.ClientRevision `
            -FilePath $temporaryPdfPath
        }
        elseif ($isWordDocument) {
          Import-DcaWordDocument `
            -Revision $teamcenterRevision `
            -DatasetName $datasetName `
            -DatasetRevision $document.ClientRevision `
            -FilePath $temporaryPdfPath
        }
        else {
          if ($isHsreDimensionalDataset) {
            $existingAdditionalDataset = if ($repairExistingHsreDataset) {
              $datasetLookup.Dataset
            }
            else {
              $null
            }

            Import-TeamcenterPdfAsAdditionalDataset `
              -Revision $teamcenterRevision `
              -DatasetName $datasetName `
              -DatasetRevision $document.ClientRevision `
              -FilePath $temporaryPdfPath `
              -ExistingDataset $existingAdditionalDataset
          }
          else {
            Import-TeamcenterPdf `
              -Revision $teamcenterRevision `
              -ItemCode $createdCode `
              -DatasetName $datasetName `
              -DatasetRevision $document.ClientRevision `
              -FilePath $temporaryPdfPath
          }
        }

        $pdfImportDuration =
        (Get-Date) -
        $pdfImportStartedAt

        Invoke-DcaDetail {

          Write-Info (
            "Retorno da importacao do ${fileKind}: " +
            "'$([string]$pdfImportResult)'"
          )
        }

        # A ausencia de excecao indica que a chamada ao importador
        # foi concluida. A verificacao posterior do relacionamento
        # ainda pode ser implementada em uma etapa futura.
        $pdfImported =
        $true

        $postImportDatasetLookup =
        if ($OriginalTifOnly) {
          Test-DcaTeamcenterDatasetTypeExists `
            -Revision $teamcenterRevision `
            -DatasetType "TIF"
        }
        elseif ($isWordDocument) {
          [PSCustomObject]@{
            Exists = $true
            Relation = "IMAN_specification"
            TypeName = "Word"
          }
        }
        else {
          Test-DcaTeamcenterDatasetExists `
            -Revision $teamcenterRevision `
            -DatasetName $datasetName `
            -DatasetRevision $document.ClientRevision
        }

        if ($null -eq $postImportDatasetLookup) {

          throw (
            "A importacao retornou sem excecao, mas a verificacao " +
            "posterior do Dataset retornou NULL."
          )
        }

        if (-not $postImportDatasetLookup.Exists) {

          throw (
            "A importacao retornou '$([string]$pdfImportResult)', " +
            "mas o Dataset '$datasetName' nao foi localizado na " +
            "revisao depois da importacao."
          )
        }

        if (
          $isHsreDimensionalDataset -and
          -not (
            Test-DcaTeamcenterDatasetHasPdfReference `
              -Dataset $postImportDatasetLookup.Dataset
          )
        ) {
          throw (
            "A importacao terminou, mas o Dataset HSRE Dimensional " +
            "'$datasetName' nao possui uma PDF_Reference valida."
          )
        }

        Invoke-DcaDetail {

          Write-Host (
            "  Verificacao posterior da importacao:"
          ) -ForegroundColor Green

          Write-Host (
            "    Dataset localizado: True"
          ) -ForegroundColor DarkGray

          Write-Host (
            "    Nome:               '$datasetName'"
          ) -ForegroundColor DarkGray

          Write-Host (
            "    Relacao:            " +
            "'$($postImportDatasetLookup.Relation)'"
          ) -ForegroundColor DarkGray

          Write-Host (
            "    Tipo tecnico:       " +
            "'$($postImportDatasetLookup.TypeName)'"
          ) -ForegroundColor DarkGray
        }

        $pdfImportedThisRun =
        $true

        $datasetAlreadyExists =
        $false
      }

      # ==================================================
      # E.3. Importar o SLDDRW da folha NDT
      # ==================================================
      # Executa depois do PDF e antes do workflow. Uma falha aqui
      # interrompe o documento, e o workflow nao e iniciado.
      if ($document.DocumentType -eq "NDT") {

        $null =
        Import-DcaNdtDrawing `
          -Revision $teamcenterRevision `
          -DatasetName $datasetName `
          -DatasetRevision $document.ClientRevision `
          -DrawingEntry $document.NdtDrawingFile `
          -TemporaryFolder (Split-Path -Path $temporaryPdfPath -Parent)

        $ndtDrawingImported =
        $true

        $locationConfiguration =
        Get-DcaTypeConfiguration `
          -DocumentType $document.DocumentType `
          -ClientRevision $document.ClientRevision `
          -TeamcenterEnvironment $script:TeamcenterEnvironment `
          -DocumentKey $document.ItemCode

        # Le o que realmente existe na revisao depois da importacao.
        $revisionContents =
        @(
          Show-DcaTeamcenterRevisionDatasets `
            -Revision $teamcenterRevision
        )

        $importLocations[(Get-DcaImportLocationKey $document.DocumentType $document.ItemCode)] =
        [PSCustomObject]@{
          SourceCode = [string]$document.ItemCode
          Environment = [string]$script:TeamcenterEnvironment
          ItemCode = [string]$createdCode
          ItemType = [string]$locationConfiguration.ItemType
          RevisionId = [string]$locationConfiguration.TeamcenterRevisionId
          RevisionType = [string]$locationConfiguration.RevisionType
          Contents = $revisionContents
          PdfSource = [string]$document.NdtPdfFile.FullName
          DrawingSource = [string]$document.NdtDrawingFile.FullName
          Workflow = $null
        }

        Write-Success (
          "Desenho NDT importado no item $createdCode, " +
          "revisao $($locationConfiguration.TeamcenterRevisionId)."
        )

        # Registra a Folha NDT para tentar o vinculo ao final do lote.
        # Se o Processo ainda nao existir, o NDT permanece criado no
        # Teamcenter e podera ser localizado quando o Processo for criado.
        $pendingNdtLinks.Add(
          [PSCustomObject]@{
            ItemCode = [string]$document.ItemCode
            Revision = $teamcenterRevision
          }
        )
      }

      # XXRE: se a revisao ja esta aprovada, aprova tambem o Dataset.
      $xxreHandled = $false

      if ($document.DocumentType -eq "DatasetOnly") {

        $revisionStatus = @(Get-DcaReleaseStatusNames -ModelObject $teamcenterRevision)
        Write-Info "Status da revisao: $($revisionStatus -join ', ')"

        if (@($revisionStatus -match '(?i)aprov|approv').Count -gt 0) {

          $xxreHandled = $true

          $xxre = Test-DcaTeamcenterDatasetExists `
            -Revision $teamcenterRevision `
            -DatasetName $datasetName

          if (-not $xxre.Exists) { throw "Dataset '$datasetName' nao localizado para aprovacao." }

          if (@(Get-DcaReleaseStatusNames -ModelObject $xxre.Dataset).Count -gt 0) {
            Write-Info "O Dataset '$datasetName' ja possui status. Workflow nao iniciado."
          }
          else {
            $template = ([string]$env:DCA_TC_APPROVED_WORKFLOW).Trim()
            if ($template -eq "") { throw "DCA_TC_APPROVED_WORKFLOW nao configurado no .env." }

            Start-TeamcenterWorkflow -WorkflowTemplate $template -Revision $teamcenterRevision
            $workflowStarted = $true
            Write-Success "Workflow de aprovacao solicitado para a revisao do Dataset '$datasetName'."
          }
        }
      }

      # ==================================================
      # F. Iniciar o workflow quando aplicavel
      # ==================================================
      $pdmState =
      ([string]$document.PdmState).Trim()

      # Quando o Dataset ja existia antes da execucao, o workflow
      # nao e repetido automaticamente. Isso evita iniciar dois
      # processos para o mesmo documento.
      if (
        $datasetAlreadyExists -and
        $document.DocumentType -ne "DatasetOnly" -and
        -not $ndtDrawingImported
      ) {

        Write-Info (
          "Nenhum arquivo novo foi importado. " +
          "O workflow nao sera repetido."
        )
      }

      $isApprovedState =
      if ($document.DocumentType -eq "DatasetOnly") {
        $pdmState -in @("Aprovado", "Verificado")
      }
      else {
        # Mantem a regra atual dos demais documentos.
        $pdmState -in @(
          "Aprovado",
          "Verificado"
        )
      }

      $newContentImported =
      (
        $pdfImportedThisRun -or
        $ndtDrawingImported
      )

      $workflowTemplate =
      $null

      $workflowLabel =
      $null

      if (
        $newContentImported -and
        $isApprovedState -and
        -not $xxreHandled
      ) {
        $workflowTemplate =
        [string]$env:DCA_TC_APPROVED_WORKFLOW

        $workflowLabel =
        "aprovacao"
      }

      if ($xxreHandled) {
        # Ja tratado no bloco do XXRE.
      }
      elseif ($null -eq $workflowLabel) {

        if (
          [string]::IsNullOrWhiteSpace(
            $pdmState
          )
        ) {

          Write-Info (
            "Estado do PDM nao identificado. " +
            "Nenhum workflow sera iniciado."
          )
        }
        else {

          Write-Info (
            "Estado no PDM: '$pdmState'. " +
            "Nenhum workflow configurado para esse estado."
          )
        }
      }
      elseif (
        [string]::IsNullOrWhiteSpace(
          $workflowTemplate
        )
      ) {

        Write-Warn (
          "Workflow de $workflowLabel nao configurado no .env. " +
          "O Item e o PDF foram mantidos sem workflow."
        )
      }
      else {

        Write-Info (
          "Estado no PDM: '$pdmState'. " +
          "Iniciando workflow de $workflowLabel..."
        )

        $workflowStartedAt =
        Get-Date

        Start-TeamcenterWorkflow `
          -WorkflowTemplate $workflowTemplate `
          -Revision $teamcenterRevision

        $workflowDuration =
        (Get-Date) -
        $workflowStartedAt

        $workflowStarted =
        $true

        $locationKey = Get-DcaImportLocationKey $document.DocumentType $document.ItemCode
        if ($importLocations.ContainsKey($locationKey)) {
          $importLocations[$locationKey].Workflow =
          "$workflowTemplate ($workflowLabel)"
        }

        Write-Success (
          "Workflow de $workflowLabel solicitado."
        )
      }
      Invoke-DcaDetail {
        Show-DcaDocumentTimes `
          -DocumentFileKind $(if ($OriginalTifOnly) { "TIF" } else { "PDF" }) `
          -Destination $destinationDuration `
          -PdfPreparation $pdfPreparationDuration `
          -DatasetLookup $datasetLookupDuration `
          -PdfImport $pdfImportDuration `
          -Workflow $workflowDuration `
          -Total ((Get-Date) - $documentStartedAt) `
          -DatasetAlreadyExists $datasetAlreadyExists `
          -DatasetLookupRequired $shouldCheckExistingDataset `
          -Failure $false
      }

      # ==================================================
      # G. Registrar o resultado para o resumo final
      # ==================================================
      $documentFinishedAt = Get-Date

      $batchResults.Add((
          New-DcaBatchResult `
            -Document $document `
            -TeamcenterCode $createdCode `
            -ItemCreated $itemCreated `
            -PdfImported $pdfImported `
            -NdtDrawingImported ([bool]$ndtDrawingImported) `
            -PdfImportedThisRun $pdfImportedThisRun `
            -DatasetAlreadyExists $datasetAlreadyExists `
            -WorkflowStarted ([bool]$workflowStarted) `
            -Succeeded $true `
            -StartedAt $documentStartedAt `
            -FinishedAt $documentFinishedAt `
            -DestinationDuration $destinationDuration `
            -PdfPreparationDuration $pdfPreparationDuration `
            -DatasetLookupDuration $datasetLookupDuration `
            -PdfImportDuration $pdfImportDuration `
            -WorkflowDuration $workflowDuration `
            -ErrorMessage $null
      ))
    }

    # Uma falha neste documento e registrada no lote, mas nao
    # interrompe o processamento dos documentos seguintes.
    catch {
      $failureTime = Get-Date
      $errorRecord = $_

      # Finaliza somente a etapa que estava em andamento quando
      # a falha ocorreu.
      if (
        $null -eq $destinationDuration -and
        $null -ne $destinationStartedAt -and
        $null -eq $pdfPreparationStartedAt
      ) {

        $destinationDuration =
        $failureTime -
        $destinationStartedAt
      }
      elseif (
        $null -eq $pdfPreparationDuration -and
        $null -ne $pdfPreparationStartedAt -and
        $null -eq $datasetLookupStartedAt
      ) {

        $pdfPreparationDuration =
        $failureTime -
        $pdfPreparationStartedAt
      }
      elseif (
        $null -eq $datasetLookupDuration -and
        $null -ne $datasetLookupStartedAt -and
        $null -eq $pdfImportStartedAt
      ) {

        $datasetLookupDuration =
        $failureTime -
        $datasetLookupStartedAt
      }
      elseif (
        $null -eq $pdfImportDuration -and
        $null -ne $pdfImportStartedAt -and
        $null -eq $workflowStartedAt
      ) {

        $pdfImportDuration =
        $failureTime -
        $pdfImportStartedAt
      }
      elseif (
        $null -eq $workflowDuration -and
        $null -ne $workflowStartedAt
      ) {

        $workflowDuration =
        $failureTime -
        $workflowStartedAt
      }

      Invoke-DcaDetail {
        $errorLine =
        $errorRecord.InvocationInfo.ScriptLineNumber

        $errorFile =
        [string]$errorRecord.InvocationInfo.ScriptName

        $errorCode =
        [string]$errorRecord.InvocationInfo.Line

        $errorStack =
        [string]$errorRecord.ScriptStackTrace

        Write-Host ""

        Write-Host (
          "  Diagnostico tecnico da falha:"
        ) -ForegroundColor Yellow

        Write-Host (
          "    Arquivo: $errorFile"
        ) -ForegroundColor DarkGray

        Write-Host (
          "    Linha:   $errorLine"
        ) -ForegroundColor DarkGray

        Write-Host (
          "    Comando: $($errorCode.Trim())"
        ) -ForegroundColor DarkGray

        Write-Host (
          "    Erro:    $($errorRecord.Exception.Message)"
        ) -ForegroundColor Red

        if (
          -not [string]::IsNullOrWhiteSpace(
            $errorStack
          )
        ) {

          Write-Host (
            "    Stack:"
          ) -ForegroundColor DarkGray

          Write-Host (
            $errorStack
          ) -ForegroundColor DarkGray
        }

        Write-Host ""
      }

      Invoke-DcaDetail {
        Show-DcaDocumentTimes `
          -Title "Tempo ate a falha:" `
          -DocumentFileKind $(if ($OriginalTifOnly) { "TIF" } else { "PDF" }) `
          -Destination $destinationDuration `
          -PdfPreparation $pdfPreparationDuration `
          -DatasetLookup $datasetLookupDuration `
          -PdfImport $pdfImportDuration `
          -Workflow $workflowDuration `
          -Total ($failureTime - $documentStartedAt) `
          -DatasetAlreadyExists $datasetAlreadyExists `
          -DatasetLookupRequired $shouldCheckExistingDataset `
          -Failure $true
      }

      $documentFinishedAt = Get-Date

      $batchResults.Add((
          New-DcaBatchResult `
            -Document $document `
            -TeamcenterCode $createdCode `
            -ItemCreated $itemCreated `
            -PdfImported $pdfImported `
            -NdtDrawingImported ([bool]$ndtDrawingImported) `
            -PdfImportedThisRun ([bool]$pdfImportedThisRun) `
            -DatasetAlreadyExists ([bool]$datasetAlreadyExists) `
            -WorkflowStarted ([bool]$workflowStarted) `
            -Succeeded $false `
            -StartedAt $documentStartedAt `
            -FinishedAt $documentFinishedAt `
            -DestinationDuration $destinationDuration `
            -PdfPreparationDuration $pdfPreparationDuration `
            -DatasetLookupDuration $datasetLookupDuration `
            -PdfImportDuration $pdfImportDuration `
            -WorkflowDuration $workflowDuration `
            -ErrorMessage $_.Exception.Message
      ))

      Write-Failure (
        "$($document.ItemCode): " +
        $_.Exception.Message
      )

      # O resultado de falha ja foi registrado em $batchResults.
      continue
    }
  }

  # NDTs sem Processo ou com falha no vinculo, marcados no resumo.
  $linkNotes =
  [System.Collections.Generic.Dictionary[string, string]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
  )

  foreach ($pendingLink in $pendingNdtLinks) {

    $linkResult =
    Add-DcaNdtDrawingToProcessFolder `
      -NdtRevision $pendingLink.Revision `
      -ProcessItemCode $pendingLink.ItemCode

    switch ([string]$linkResult.Status) {
      "ProcessoNaoEncontrado" { $linkNotes[$pendingLink.ItemCode] = "Sem Processo" }
      "NaoConfirmado"         { $linkNotes[$pendingLink.ItemCode] = "Vinculo nao confirmado" }
      "Erro"                  { $linkNotes[$pendingLink.ItemCode] = "Falha no vinculo" }
    }

    Invoke-DcaDetail {
      Show-DcaNdtLinkResult -Result $linkResult -ItemCode $pendingLink.ItemCode
    }
  }

  # ============================================================
  # 8. RESUMO FINAL
  # ============================================================

  Write-Section `
    -Title "Resumo da importacao (Teamcenter de $($script:TeamcenterEnvironment))"

  Write-AnimatedLine ""

  # Uma linha por documento.
  foreach ($result in $batchResults) {

    $locationKey = Get-DcaImportLocationKey $result.DocumentType $result.ItemCode

    $cardRevision = ([string]$result.ClientRevision).Trim().ToUpperInvariant()
    $revision = $cardRevision

    # NDT: usa a revisao lida do que foi importado.
    if ($importLocations.ContainsKey($locationKey)) {
      $revision = [string]$importLocations[$locationKey].RevisionId
    }
    # Demais tipos: usa a revisao realmente enviada ao Teamcenter.
    elseif ($result.DocumentType -ne "DatasetOnly") {
      try {
        $revisionConfig = Get-DcaTypeConfiguration `
          -DocumentType $result.DocumentType `
          -ClientRevision $cardRevision `
          -TeamcenterEnvironment $script:TeamcenterEnvironment `
          -DocumentKey $result.ItemCode 6>$null

        $sentRevision = ([string]$revisionConfig.TeamcenterRevisionId).Trim()
        if ($sentRevision) { $revision = $sentRevision }
      }
      catch { }
    }

    # Nota curta quando a revisao enviada difere da revisao do cartao.
    if ($revision -ne $cardRevision) {
      $revision = "$revision (cartao: $cardRevision)"
    }

    $line = "  {0,-18} Rev {1,-22}" -f $result.ItemCode, $revision

    if (-not $result.Succeeded) {
      $partial = if ($result.ItemCreated) { "(Item criado) " } else { "" }
      $shortError = ([string]$result.ErrorMessage -split '\r?\n')[0]
      Write-Host "$line FALHOU  $partial$shortError" -ForegroundColor Red
      continue
    }

    $status =
    if ($result.DatasetAlreadyExists -and -not $result.NdtDrawingImported) { "Ja existia" }
    elseif ($result.WorkflowStarted) { "OK  aprovacao" }
    else { "OK" }

    Write-Host ("{0} {1,-16}" -f $line, $status) -ForegroundColor Green -NoNewline

    if ($result.DocumentType -eq "NDT" -and $linkNotes.ContainsKey([string]$result.ItemCode)) {
      Write-Host $linkNotes[[string]$result.ItemCode] -ForegroundColor Yellow
    }
    else {
      Write-Host ""
    }

    if ($importLocations.ContainsKey($locationKey)) {
      Invoke-DcaDetail { Show-DcaNdtImportLocation -Location $importLocations[$locationKey] }
    }
  }

  $successCount =
  @(
    $batchResults |
      Where-Object {
      $_.Succeeded
    }
  ).Count

  $failureCount =
  @(
    $batchResults |
      Where-Object {
      -not $_.Succeeded
    }
  ).Count

  Write-AnimatedLine ""

  Write-Host (
    "  Importados: $successCount"
  ) -ForegroundColor Green

  Write-Host (
    "  Falharam:   $failureCount"
  ) -ForegroundColor Yellow

  Write-Host (
    "  Total:      $($batchResults.Count)"
  ) -ForegroundColor Gray

  # ============================================================
  # RESUMO DOS TEMPOS DA EXECUCAO
  # ============================================================
  #
  # O resumo e exibido somente no modo Details. Os tempos das
  # etapas representam a soma dos valores registrados em cada
  # documento do lote.
  Invoke-DcaDetail {

    $batchProcessingFinishedAt =
    Get-Date

    $batchProcessingDuration =
    $batchProcessingFinishedAt -
    $batchProcessingStartedAt

    $executionDuration =
    $null

    if (
      $null -ne $script:DcaExecutionStartedAt
    ) {

      $executionDuration =
      $batchProcessingFinishedAt -
      $script:DcaExecutionStartedAt
    }

    $resultsArray = $batchResults.ToArray()

    $destinationTotalSeconds = Get-DcaResultSecondsTotal $resultsArray "DestinationSeconds"
    $pdfPreparationTotalSeconds = Get-DcaResultSecondsTotal $resultsArray "PdfPreparationSeconds"
    $datasetLookupTotalSeconds = Get-DcaResultSecondsTotal $resultsArray "DatasetLookupSeconds"
    $pdfImportTotalSeconds = Get-DcaResultSecondsTotal $resultsArray "PdfImportSeconds"
    $workflowTotalSeconds = Get-DcaResultSecondsTotal $resultsArray "WorkflowSeconds"
    $documentTotalSeconds = Get-DcaResultSecondsTotal $resultsArray "DurationSeconds"

    $measuredStagesTotalSeconds =
    (
      [double]$destinationTotalSeconds +
      [double]$pdfPreparationTotalSeconds +
      [double]$datasetLookupTotalSeconds +
      [double]$pdfImportTotalSeconds +
      [double]$workflowTotalSeconds
    )

    $otherDocumentSeconds =
    [double]$documentTotalSeconds -
    $measuredStagesTotalSeconds

    # Pequenas diferencas negativas podem ocorrer por causa do
    # arredondamento individual dos tempos.
    if ($otherDocumentSeconds -lt 0) {

      $otherDocumentSeconds =
      0
    }

    $unaccountedExecutionSeconds =
    $batchProcessingDuration.TotalSeconds -
    $documentTotalSeconds

    $searchPreparationSeconds = 0.0

    if ($null -ne $script:DcaExecutionStartedAt) {

      $searchPreparationSeconds =
      (
        $batchProcessingStartedAt -
        $script:DcaExecutionStartedAt
      ).TotalSeconds
    }

    if ($unaccountedExecutionSeconds -lt 0) {

      $unaccountedExecutionSeconds =
      0
    }

    $averageDocumentSeconds =
    0

    if ($batchResults.Count -gt 0) {

      $averageDocumentSeconds =
      $documentTotalSeconds /
      $batchResults.Count
    }

    Write-Host ""

    Write-Host (
      "  Resumo total do tempo:"
    ) -ForegroundColor Cyan

    Write-Host (
      "    Busca ate iniciar importacao: {0,7:N2} s" -f
      $searchPreparationSeconds
    ) -ForegroundColor Yellow

    # ==========================================================
    # TEMPOS ACUMULADOS DAS PESQUISAS DE PASTA
    # ==========================================================

    if ($script:DcaFolderLoadCount -gt 0) {

      if ($script:DcaFolderSearchTotalSeconds -gt 0.01) {

        Write-Host (
          "    Pesquisa dos PDFs em pasta: {0,9:N2} s" -f
          $script:DcaFolderSearchTotalSeconds
        ) -ForegroundColor DarkGray
      }

      if ($script:DcaFolderPdmReadTotalSeconds -gt 0.01) {

        Write-Host (
          "    Leitura dos dados do PDM:   {0,9:N2} s" -f
          $script:DcaFolderPdmReadTotalSeconds
        ) -ForegroundColor DarkGray
      }

      if ($script:DcaFolderTotalSeconds -gt 0.01) {

        Write-Host (
          "    Total das pesquisas pasta: {0,9:N2} s" -f
          $script:DcaFolderTotalSeconds
        ) -ForegroundColor Yellow
      }

      Write-Host (
        "    Pastas carregadas:          {0,9}" -f
        $script:DcaFolderLoadCount
      ) -ForegroundColor DarkGray

      Write-Host (
        "    Documentos lidos nas pastas:{0,9}" -f
        $script:DcaFolderDocumentCount
      ) -ForegroundColor DarkGray

      if (
        $script:DcaFolderDocumentCount -gt 0 -and
        $script:DcaFolderPdmReadTotalSeconds -gt 0.01
      ) {

        $folderAverageMilliseconds =
        (
          $script:DcaFolderPdmReadTotalSeconds *
          1000
        ) /
        $script:DcaFolderDocumentCount

        Write-Host (
          "    Media PDM por documento:   {0,9:N0} ms" -f
          $folderAverageMilliseconds
        ) -ForegroundColor DarkGray
      }

      Write-Host ""
    }

    # Exibe somente tempos superiores a zero.
    if ($destinationTotalSeconds -gt 0.01) {

      Write-Host (
        "    Destino Teamcenter:       {0,10:N2} s" -f
        $destinationTotalSeconds
      ) -ForegroundColor DarkGray
    }

    if ($pdfPreparationTotalSeconds -gt 0.1) {

      Write-Host (
        "    Preparacao dos PDFs:      {0,10:N2} s" -f
        $pdfPreparationTotalSeconds
      ) -ForegroundColor DarkGray
    }

    if ($datasetLookupTotalSeconds -gt 0.1) {

      Write-Host (
        "    Busca de Datasets:        {0,10:N2} s" -f
        $datasetLookupTotalSeconds
      ) -ForegroundColor DarkGray
    }

    if ($pdfImportTotalSeconds -gt 0.1) {

      Write-Host (
        "    Importacao dos PDFs:      {0,10:N2} s" -f
        $pdfImportTotalSeconds
      ) -ForegroundColor DarkGray
    }

    if ($workflowTotalSeconds -gt 0.01) {

      Write-Host (
        "    Workflows:                {0,10:N2} s" -f
        $workflowTotalSeconds
      ) -ForegroundColor DarkGray
    }

    if ($measuredStagesTotalSeconds -gt 0.01) {

      Write-Host (
        "    Etapas medidas:           {0,10:N2} s" -f
        $measuredStagesTotalSeconds
      ) -ForegroundColor Gray
    }

    if ($otherDocumentSeconds -gt 0.01) {

      Write-Host (
        "    Outras operacoes:         {0,10:N2} s" -f
        $otherDocumentSeconds
      ) -ForegroundColor DarkGray
    }

    if ($documentTotalSeconds -gt 0.01) {

      Write-Host (
        "    Total dos documentos:     {0,10:N2} s" -f
        $documentTotalSeconds
      ) -ForegroundColor Gray
    }

    if (
      $batchResults.Count -gt 0 -and
      $averageDocumentSeconds -gt 0
    ) {

      Write-Host (
        "    Media por documento:      {0,10:N2} s" -f
        $averageDocumentSeconds
      ) -ForegroundColor DarkGray
    }

    if ($unaccountedExecutionSeconds -gt 0.01) {

      Write-Host (
        "    Intervalos do lote:       {0,10:N2} s" -f
        $unaccountedExecutionSeconds
      ) -ForegroundColor DarkGray
    }

    if ($batchProcessingDuration.TotalSeconds -gt 0) {

      Write-Host (
        "    Processamento do lote:    {0,10:N2} s" -f
        $batchProcessingDuration.TotalSeconds
      ) -ForegroundColor Yellow
    }

    if (
      $null -ne $executionDuration -and
      $executionDuration.TotalSeconds -gt 0
    ) {

      Write-Host (
        "    Execucao completa:        {0,10:N2} s" -f
        $executionDuration.TotalSeconds
      ) -ForegroundColor White
    }
  }

  # ============================================================
  # 9. EXPORTAR O RELATORIO CSV
  # ============================================================

  try {

    $null =
    Export-DcaBatchReport `
      -Results $batchResults.ToArray() `
      -Environment ([string]$script:TeamcenterEnvironment) `
      -ExecutionStartedAt $script:DcaExecutionStartedAt
  }
  catch {

    Write-Warn (
      "Nao foi possivel criar o relatorio CSV: " +
      $_.Exception.Message
    )
  }

  if ($failureCount -gt 0) {
    return 1
  }
  return 0
}
# ============================================================
# PONTO DE ENTRADA E CODIGO DE SAIDA
# ============================================================
#
# Codigo 0:
#   Todos os documentos foram processados com sucesso ou a
#   operacao foi cancelada antes de efetuar alteracoes.
#
# Codigo 1:
#   O fluxo principal falhou ou pelo menos um documento do
#   lote nao foi processado com sucesso.

# Prepara o log e o caminho do relatorio antes de iniciar o fluxo
# principal. Uma falha ao criar o log nao impede a importacao.

try {

  Initialize-DcaExecutionArtifacts -ProjectRoot $PSScriptRoot
}
catch {

  Write-Warn (
    "Nao foi possivel preparar os arquivos da execucao: " +
    $_.Exception.Message
  )
}

# O valor inicial indica falha por seguranca. O retorno de
# Invoke-DcaMain substitui esse valor quando o fluxo termina.
$exitCode = 1

try {

  $exitCode =
  @(
    Invoke-DcaMain
  ) |
    Select-Object -Last 1
}
catch {

  Write-Failure $_.Exception.Message
  Write-DcaLogLine -Message ("Stack: " + [string]$_.ScriptStackTrace) -Level "ERRO"

  $exitCode =
  1
}
finally {

  Stop-DcaExecutionLog -ExitCode ([int]$exitCode)
}

exit ([int]$exitCode)
