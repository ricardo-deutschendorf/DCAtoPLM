# ============================================================
# LOGS E RELATORIOS DA EXECUCAO
# ============================================================
# Cria logs e relatorios CSV da execucao e carrega falhas para
# nova tentativa. Nenhuma senha deve ser registrada.
# ============================================================

# Converte valores textuais comuns em booleano.
function ConvertTo-DcaReportBoolean {
  param($Value)

  return ([string]$Value).Trim() -match '^(?i:true|1|sim|yes)$'
}

function Get-DcaPositiveIntegerSetting {
  param(
    [string]$Name,
    [int]$Default,
    [int]$Minimum = 0,
    [int]$Maximum = 60
  )

  $rawValue = ([string][System.Environment]::GetEnvironmentVariable($Name)).Trim()
  $parsedValue = 0
  if (-not [int]::TryParse($rawValue, [ref]$parsedValue) -or
    $parsedValue -lt $Minimum -or $parsedValue -gt $Maximum) {
    return $Default
  }
  return $parsedValue
}

function Get-DcaExpectedTeamcenterHost {
  param(
    [Parameter(Mandatory)]
    [ValidateSet("Teste", "Processo")]
    [string]$Environment
  )

  switch ($Environment) {
    "Teste" { return "perto30-novo.perto.com.br" }
    "Processo" { return "perto37-novo.perto.com.br" }
  }
}

function Invoke-DcaControlledRetry {
  param(
    [Parameter(Mandatory)][scriptblock]$Operation,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$OperationName,
    [int]$AttemptCount = (Get-DcaPositiveIntegerSetting -Name "DCA_RETRY_COUNT" -Default 2 -Minimum 0 -Maximum 10),
    [int]$DelaySeconds = (Get-DcaPositiveIntegerSetting -Name "DCA_RETRY_DELAY_SECONDS" -Default 2 -Minimum 1 -Maximum 60)
  )

  $lastException = $null
  for ($attempt = 0; $attempt -le $AttemptCount; $attempt++) {
    try {
      return & $Operation
    }
    catch {
      $lastException = $_.Exception
      if ($attempt -ge $AttemptCount) { break }

      Write-Warn (
        "$OperationName falhou na tentativa $($attempt + 1)/$($AttemptCount + 1). " +
        "Nova tentativa em $DelaySeconds s."
      )
      Start-Sleep -Seconds $DelaySeconds
    }
  }

  throw $lastException
}

function Test-DcaStartupConfiguration {
  $errors = [System.Collections.Generic.List[string]]::new()
  $environment = ([string]$env:DCA_TC_ENV).Trim()
  if (-not ($Preview -or $ExportExcel)) {
    if ($environment -notin @("Teste", "Processo")) {
      $errors.Add("DCA_TC_ENV deve ser Teste ou Processo.")
    }

    $environmentPrefix = if ($environment -ieq "Processo") { "PROCESS" } else { "TEST" }
    $url = if ($environmentPrefix -eq "PROCESS") { [string]$env:DCA_TC_PROCESS_URL } else { [string]$env:DCA_TC_TEST_URL }
    $user = if ($environmentPrefix -eq "PROCESS") { [string]$env:DCA_TC_PROCESS_USER } else { [string]$env:DCA_TC_TEST_USER }
    $expectedEnvironment = if ($environmentPrefix -eq "PROCESS") { "Processo" } else { "Teste" }
    $expectedHost = Get-DcaExpectedTeamcenterHost -Environment $expectedEnvironment

    $parsedUri = $null
    if (-not [System.Uri]::TryCreate($url.Trim(), [System.UriKind]::Absolute, [ref]$parsedUri) -or
      $parsedUri.Scheme -notin @("http", "https")) {
      $errors.Add("A URL do Teamcenter do ambiente ativo esta ausente ou invalida.")
    }
    elseif ($parsedUri.Host -ine $expectedHost) {
      $errors.Add("DCA_TC_ENV=$environment exige o host '$expectedHost', mas a URL configurada aponta para '$($parsedUri.Host)'.")
    }
    if ([string]::IsNullOrWhiteSpace($user)) {
      $errors.Add("O usuario do Teamcenter do ambiente ativo esta vazio.")
    }
  }

  $temporaryFolder = ([string]$env:DCA_TEMP_FOLDER).Trim()
  if ([string]::IsNullOrWhiteSpace($temporaryFolder)) {
    $errors.Add("DCA_TEMP_FOLDER esta vazio.")
  }

  if (-not ($Preview -or $ExportExcel)) {
    $importerPath = ([string]$env:DCA_IMPORTER_PATH).Trim()
    $importerSource = ([string]$env:DCA_IMPORTER_SOURCE).Trim()
    $importerDestination = ([string]$env:DCA_IMPORTER_DESTINATION).Trim()
    if ([string]::IsNullOrWhiteSpace($importerPath)) {
      $errors.Add("DCA_IMPORTER_PATH esta vazio.")
    }
    elseif (-not (Test-Path -LiteralPath $importerPath -PathType Leaf) -and
      ([string]::IsNullOrWhiteSpace($importerSource) -or [string]::IsNullOrWhiteSpace($importerDestination))) {
      $errors.Add("O Importar GD nao existe e DCA_IMPORTER_SOURCE/DCA_IMPORTER_DESTINATION nao estao configurados.")
    }
  }

  if (-not $NoVaultApi) {
    $vaultName = ([string]$env:DCA_VAULT_NAME).Trim()
    $pdmLibrary = ([string]$env:DCA_PDM_LIB).Trim()
    if ([string]::IsNullOrWhiteSpace($vaultName)) {
      $errors.Add("DCA_VAULT_NAME esta vazio.")
    }
    if ([string]::IsNullOrWhiteSpace($pdmLibrary) -or -not (Test-Path -LiteralPath $pdmLibrary -PathType Leaf)) {
      $errors.Add("DCA_PDM_LIB nao aponta para Interop.EdmLib.dll.")
    }
  }

  if ($errors.Count -gt 0) {
    throw ("Configuracao incompleta:`n- " + ($errors -join "`n- "))
  }

  return $true
}

# Encerra o log da execucao.
function Stop-DcaExecutionLog {
    param([int]$ExitCode = -1)

    if ($script:DcaTranscriptStarted -ne $true) { return }

    try {
        Write-Info "Encerrando o log da execucao."

        if (-not [string]::IsNullOrEmpty($script:DcaLogPendingText)) {
            Write-DcaLogLine -Message $script:DcaLogPendingText
            $script:DcaLogPendingText = ""
        }

        $elapsed = (Get-Date) - $script:DcaExecutionStartedAt
        Write-DcaLogLine ("Relatorio CSV: {0}" -f $script:DcaReportFilePath)
        Write-DcaLogLine (
            "Fim: {0} | Duracao: {1:N1} s | Codigo de saida: {2}" -f
            (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $elapsed.TotalSeconds, $ExitCode
        )
    }
    catch {
    }
    finally {
        $script:DcaTranscriptStarted = $false
    }
}

# Retorna uma coluna opcional do relatorio ou texto vazio.
function Get-DcaReportOptionalText {
  param(
    [Parameter(Mandatory)]$Row,
    [Parameter(Mandatory)][string[]]$AvailableColumns,
    [Parameter(Mandatory)][string]$Column
  )

  if ($AvailableColumns -notcontains $Column) { return "" }
  return ([string]$Row.$Column).Trim()
}

# Cria uma planilha XLSX simples sem depender do Microsoft Excel ou de modulos externos.
function Export-DcaApprovalExcel {
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$FilePath
  )

  if ($Rows.Count -gt 1048575) {
    throw "A quantidade de resultados excede o limite de linhas do Excel."
  }

  Add-Type -AssemblyName System.IO.Compression
  Add-Type -AssemblyName System.IO.Compression.FileSystem

  $worksheet = [System.Text.StringBuilder]::new()
  [void]$worksheet.Append(
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>' +
    '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>'
  )

  $excelRows = [System.Collections.Generic.List[object]]::new()
  $excelRows.Add([PSCustomObject]@{
      ItemId = "ID"
      PdmApprover = "Aprovador PDM"
      PdmApprovalDate = "Data aprovador PDM"
    })
  foreach ($row in $Rows) {
    $excelRows.Add($row)
  }

  $rowNumber = 0
  foreach ($row in $excelRows) {
    $rowNumber++
    [void]$worksheet.Append(('<row r="{0}">' -f $rowNumber))

    $values = @($row.ItemId, $row.PdmApprover, $row.PdmApprovalDate)
    $columns = @("A", "B", "C")
    for ($columnIndex = 0; $columnIndex -lt $values.Count; $columnIndex++) {
      $cellReference = "{0}{1}" -f $columns[$columnIndex], $rowNumber
      $cellText = ([string]$values[$columnIndex]) -replace '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''
      $escapedText = [System.Security.SecurityElement]::Escape($cellText)
      [void]$worksheet.Append(
        ('<c r="{0}" t="inlineStr"><is><t xml:space="preserve">{1}</t></is></c>' -f
          $cellReference, $escapedText)
      )
    }

    [void]$worksheet.Append("</row>")
  }
  [void]$worksheet.Append("</sheetData></worksheet>")

  $parts = [ordered]@{
    "[Content_Types].xml" = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>'
    "_rels/.rels" = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/></Relationships>'
    "xl/workbook.xml" = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Aprovadores PDM" sheetId="1" r:id="rId1"/></sheets></workbook>'
    "xl/_rels/workbook.xml.rels" = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>'
    "xl/worksheets/sheet1.xml" = $worksheet.ToString()
  }

  $archive = $null
  try {
    $archive = [System.IO.Compression.ZipFile]::Open(
      $FilePath,
      [System.IO.Compression.ZipArchiveMode]::Create
    )

    foreach ($partName in $parts.Keys) {
      $entry = $archive.CreateEntry([string]$partName)
      $stream = $entry.Open()
      try {
        $writer = [System.IO.StreamWriter]::new(
          $stream,
          [System.Text.UTF8Encoding]::new($false)
        )
        try {
          $writer.Write([string]$parts[$partName])
        }
        finally {
          $writer.Dispose()
        }
      }
      finally {
        $stream.Dispose()
      }
    }
  }
  finally {
    if ($null -ne $archive) {
      $archive.Dispose()
    }
  }

  return $FilePath
}

# Prepara os caminhos e inicia o log da execucao.
function Initialize-DcaExecutionArtifacts {
  param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ProjectRoot
  )

  $script:DcaExecutionStartedAt = Get-Date
  $script:DcaExecutionId = $script:DcaExecutionStartedAt.ToString("yyyyMMdd_HHmmss_fff")

  $temporaryFolder = ([string]$env:DCA_TEMP_FOLDER).Trim()
  if ([string]::IsNullOrWhiteSpace($temporaryFolder)) {
    throw "DCA_TEMP_FOLDER deve ser configurado no arquivo .env antes da preparacao dos logs e relatorios."
  }

  $logFolder = Join-Path $temporaryFolder "logs"
  $reportFolder = Join-Path $temporaryFolder "reports"
  $runFolder = Join-Path (Join-Path $temporaryFolder "runs") $script:DcaExecutionId
  $script:DcaRunTemporaryFolder = $runFolder

  foreach ($folder in @($logFolder, $reportFolder, $runFolder)) {
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
      $null = New-Item -Path $folder -ItemType Directory -Force -ErrorAction Stop
    }
  }

  $script:DcaLogFilePath = Join-Path $logFolder "DCAtoPLM_$($script:DcaExecutionId).log"
  $script:DcaReportFilePath = Join-Path $reportFolder "DCAtoPLM_$($script:DcaExecutionId).csv"
  $script:DcaTranscriptStarted = $false

  $script:DcaTranscriptStarted = $false
  $script:DcaLogPendingText = ""
  $script:DcaLogLastWasBlank = $false
  $script:DcaInDetail = $false
  $script:DcaTypeConfigurationLoggedKeys = @{}

  try {
    # Garante que o arquivo exista e passa a gravar nele.
    $null = New-Item -Path $script:DcaLogFilePath -ItemType File -Force -ErrorAction Stop
    $script:DcaTranscriptStarted = $true

    Write-DcaLogLine "DCAtoPLM - execucao $($script:DcaExecutionId)"
    Write-DcaLogLine "Inicio: $($script:DcaExecutionStartedAt.ToString('yyyy-MM-dd HH:mm:ss'))"
    Write-DcaLogLine "Usuario: $env:USERNAME | Maquina: $env:COMPUTERNAME | PowerShell: $($PSVersionTable.PSVersion)"
    Write-DcaLogLine (
      "Parametros: Details(console)=$([bool]$Details) Preview=$([bool]$Preview) " +
      "ExportExcel=$([bool]$ExportExcel) " +
      "NoVaultApi=$([bool]$NoVaultApi) RecoverExisting=$([bool]$RecoverExisting) " +
      "RetryReport='$RetryReport' SourceCode='$SourceCode'"
    )
    Write-DcaLogLine "Ambiente configurado: $([string]$env:DCA_TC_ENV)"
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $mainScript = Join-Path $ProjectRoot "import_dcaPdfToTeamcenter.ps1"
    $scriptDate = if (Test-Path -LiteralPath $mainScript) {
      (Get-Item -LiteralPath $mainScript).LastWriteTime.ToString("yyyy-MM-dd HH:mm")
    }
    else { "?" }

    Write-DcaLogLine "Script: $mainScript (alterado em $scriptDate)"
    Write-DcaLogLine "Raiz de pesquisa: $SearchRoot | Vault: $VaultName | Pasta temporaria: $env:DCA_TEMP_FOLDER | Administrador: $isAdmin"
    Write-DcaLogLine "O log sempre inclui os detalhes, independente de -Details."

    Write-Info "Log da execucao: $script:DcaLogFilePath"
  }
  catch {
    Write-Warn "Nao foi possivel iniciar o arquivo de log: $($_.Exception.Message)"
  }
}

# Exporta os resultados individuais do lote em CSV.
function Export-DcaBatchReport {
  param(
    [Parameter(Mandatory)]
    [ValidateNotNull()]
    [object[]]$Results,

    [string]$Environment,
    [datetime]$ExecutionStartedAt
  )

  if ($ExecutionStartedAt -eq [datetime]::MinValue) {
    $ExecutionStartedAt = if ($script:DcaExecutionStartedAt -is [datetime]) {
      $script:DcaExecutionStartedAt
    }
    else {
      Get-Date
    }
  }

  if ($Results.Count -eq 0) {
    Write-Warn "O relatorio CSV nao foi criado porque o lote nao possui resultados."
    return $null
  }

  if ([string]::IsNullOrWhiteSpace([string]$script:DcaReportFilePath)) {
    throw "O caminho do relatorio CSV nao foi preparado."
  }

  $finishedAt = Get-Date
  $startedText = $ExecutionStartedAt.ToString("yyyy-MM-dd HH:mm:ss")
  $finishedText = $finishedAt.ToString("yyyy-MM-dd HH:mm:ss")

  $reportRows = foreach ($result in $Results) {
    $operationText = switch ([string]$result.Operation) {
      "DatasetOnly" {
        "Importar Dataset em revisao existente"
      }
      "RecoverExisting" {
        if ([string]$result.DocumentType -eq "NDT") {
          "Recuperar Item NDT e completar PDF ou SLDDRW"
        }
        else {
          "Recuperar Item existente e importar Dataset"
        }
      }
      "CreateItem" {
        if ([string]$result.DocumentType -eq "NDT") {
          "Criar Item NDT e importar PDF e SLDDRW"
        }
        else {
          "Criar Item e importar Dataset"
        }
      }
      default {
        "Operacao nao identificada"
      }
    }

    [PSCustomObject][ordered]@{
      ExecutionId = [string]$script:DcaExecutionId
      ExecutionStartedAt = $startedText
      ExecutionFinishedAt = $finishedText
      Environment = [string]$Environment
      ItemCode = [string]$result.ItemCode
      ItemName = [string]$result.ItemName
      TeamcenterCode = [string]$result.TeamcenterCode
      ClientRevision = [string]$result.ClientRevision
      DocumentType = [string]$result.DocumentType
      PdmState = [string]$result.PdmState
      Approver = [string]$result.Approver
      ApprovalDate = [string]$result.ApprovalDate
      Operation = [string]$result.Operation
      OperationDescription = $operationText
      ItemCreated = [bool]$result.ItemCreated
      PdfImported = [bool]$result.PdfImported
      NdtDrawingImported = [bool]$result.NdtDrawingImported
      PdfImportedThisRun = [bool]$result.PdfImportedThisRun
      DatasetAlreadyExists = [bool]$result.DatasetAlreadyExists
      WorkflowStarted = [bool]$result.WorkflowStarted
      Succeeded = [bool]$result.Succeeded
      Status = if ($result.Succeeded) { "Sucesso" } else { "Falha" }
      DocumentStartedAt = [string]$result.DocumentStartedAt
      DocumentFinishedAt = [string]$result.DocumentFinishedAt
      DurationSeconds = $result.DurationSeconds
      DestinationSeconds = $result.DestinationSeconds
      PdfPreparationSeconds = $result.PdfPreparationSeconds
      DatasetLookupSeconds = $result.DatasetLookupSeconds
      PdfImportSeconds = $result.PdfImportSeconds
      WorkflowSeconds = $result.WorkflowSeconds
      SourceFile = [string]$result.SourceFile
      NdtPdfFile = [string]$result.NdtPdfFile
      NdtDrawingFile = [string]$result.NdtDrawingFile
      ErrorMessage = [string]$result.ErrorMessage
    }
  }

  $reportRows | Export-Csv `
    -LiteralPath $script:DcaReportFilePath `
    -NoTypeInformation `
    -Encoding UTF8 `
    -Delimiter ";" `
    -Force

  if (-not (Test-Path -LiteralPath $script:DcaReportFilePath -PathType Leaf)) {
    throw "O relatorio CSV nao foi criado no caminho esperado."
  }

  $reportFile = Get-Item `
    -LiteralPath $script:DcaReportFilePath `
    -ErrorAction Stop

  if ($reportFile.Length -le 0) {
    throw "O relatorio CSV foi criado, mas ficou vazio."
  }

  Write-Success "Relatorio CSV criado: $script:DcaReportFilePath"
  return $script:DcaReportFilePath
}

# Carrega falhas de um relatorio CSV para nova tentativa.
function Import-DcaRetryReport {
  param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$FilePath
  )

  if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
    throw "O relatorio informado para nova tentativa nao foi encontrado: '$FilePath'."
  }

  if ([System.IO.Path]::GetExtension($FilePath) -ine ".csv") {
    throw "O arquivo informado em -RetryReport deve possuir extensao CSV."
  }

  $rows = @(
    Import-Csv `
      -LiteralPath $FilePath `
      -Delimiter ";" `
      -Encoding UTF8 `
      -ErrorAction Stop
  )

  if ($rows.Count -eq 0) {
    throw "O relatorio informado nao possui resultados."
  }

  $requiredColumns = @(
    "ItemCode"
    "ItemName"
    "ClientRevision"
    "DocumentType"
    "PdmState"
    "Operation"
    "ItemCreated"
    "PdfImported"
    "WorkflowStarted"
    "Succeeded"
    "SourceFile"
    "ErrorMessage"
  )

  $columns = @($rows[0].PSObject.Properties.Name)
  $missingColumns = @($requiredColumns | Where-Object { $_ -notin $columns })

  if ($missingColumns.Count -gt 0) {
    throw "O relatorio nao possui todas as colunas obrigatorias: $($missingColumns -join ', ')"
  }

  $retryRows = [System.Collections.Generic.List[object]]::new()

  foreach ($row in $rows) {
    if (ConvertTo-DcaReportBoolean $row.Succeeded) { continue }

    $pdfImported = ConvertTo-DcaReportBoolean $row.PdfImported
    $itemCreated = ConvertTo-DcaReportBoolean $row.ItemCreated
    $drawingImported = if ($columns -contains "NdtDrawingImported") {
      ConvertTo-DcaReportBoolean $row.NdtDrawingImported
    }
    else {
      $false
    }

    $documentType = ([string]$row.DocumentType).Trim()
    $needsDrawing = $documentType -eq "NDT" -and -not $drawingImported

    if ($pdfImported -and -not $needsDrawing) {
      Write-Warn "O documento '$($row.ItemCode)' nao sera reprocessado porque todos os arquivos esperados ja foram importados."
      continue
    }

    if ($needsDrawing) {
      Write-Info "O NDT '$($row.ItemCode)' sera reprocessado porque o desenho SLDDRW ainda nao foi confirmado."
    }

    $itemCode = ([string]$row.ItemCode).Trim()
    $clientRevision = ([string]$row.ClientRevision).Trim()
    $sourceFile = ([string]$row.SourceFile).Trim()

    if ($documentType -eq "NDT" -and
      $columns -contains "NdtDrawingFile" -and
      -not [string]::IsNullOrWhiteSpace([string]$row.NdtDrawingFile)) {
      $sourceFile = ([string]$row.NdtDrawingFile).Trim()
    }

    if (@($itemCode, $clientRevision, $documentType, $sourceFile) |
      Where-Object {[string]::IsNullOrWhiteSpace([string]$_) }) {
      Write-Warn "Uma linha do relatorio foi ignorada porque nao possui codigo, revisao, tipo ou caminho do arquivo."
      continue
    }

    if (-not (Test-Path -LiteralPath $sourceFile -PathType Leaf)) {
      Write-Warn "O documento '$itemCode' foi ignorado porque o arquivo de origem nao foi encontrado: '$sourceFile'."
      continue
    }

    $retryMode = if ($documentType -eq "DatasetOnly") {
      "DatasetOnly"
    }
    elseif ($itemCreated) {
      "RecoverExisting"
    }
    else {
      "CreateItem"
    }

    $retryRows.Add([PSCustomObject]@{
        ItemCode = $itemCode
        ItemName = ([string]$row.ItemName).Trim()
        ClientRevision = $clientRevision.ToUpperInvariant()
        DocumentType = $documentType
        PdmState = ([string]$row.PdmState).Trim()
        SourceFile = $sourceFile
        NdtDrawingImported = $drawingImported
        RetryMode = $retryMode
        Approver = Get-DcaReportOptionalText $row $columns "Approver"
        ApprovalDate = Get-DcaReportOptionalText $row $columns "ApprovalDate"
        PreviousError = [string]$row.ErrorMessage
    })
  }

  if ($retryRows.Count -eq 0) {
    throw "O relatorio nao possui falhas que possam ser reprocessadas com seguranca."
  }

  Write-Info "Falhas carregadas para nova tentativa: $($retryRows.Count)"
  return $retryRows.ToArray()
}
