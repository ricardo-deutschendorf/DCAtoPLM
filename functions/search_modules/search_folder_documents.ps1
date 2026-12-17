# ============================================================
# LEITURA DOS DOCUMENTOS DE UMA PASTA
# ============================================================
# Carrega os documentos diretamente dentro de uma pasta (sem subpastas;
# elas ficam com o modulo de navegacao).
#   1. busca pelo indice do Vault ou, sem API, pelo sistema de arquivos;
#   2. interpreta o nome (codigo, revisao, titulo) e consulta o estado no PDM;
#   3. complementa revisao e descricao pelo cartao de dados;
#   4. prepara o objeto usado pelo lote e acumula os tempos.
# Arquivos aceitos: PDFs nas categorias comuns e SLDDRW em NDT.
# Nenhum arquivo e alterado ou importado aqui.
# ============================================================

function Get-DcaDocumentsFromFolderPath {
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$FolderOption,
    $Vault,
    # Oculta diagnosticos individuais durante a leitura.
    [switch]$SuppressItemDetails,
    [switch]$OriginalTifOnly
  )

  # Preserva o Details geral, mas permite silenciar cada documento.
  $showItemDetails = $Details -and -not $SuppressItemDetails

  $folderTotalTimer = [System.Diagnostics.Stopwatch]::StartNew()

  $folderFullName = ([string]$FolderOption.FullName).Trim()
  $documentType = ([string]$FolderOption.DocumentType).Trim()

  # Corrige configuracoes antigas em que XXDA e XXRE eram
  # classificados como DatasetOnly.
  if (
    $documentType -ieq "DatasetOnly" -or
    [string]::IsNullOrWhiteSpace($documentType)
  ) {
    $wordFolderCategory =
    Get-DcaWordCategoryFromPath `
      -Path $folderFullName

    if ($wordFolderCategory -ieq "XXDA") {
      $documentType = "XXDA"
    }
    elseif ($wordFolderCategory -ieq "XXRE") {
      $documentType = "XXRE"
    }
  }

  if (-not $folderFullName) { throw "FolderOption nao possui um caminho completo valido." }
  if (-not (Test-Path -LiteralPath $folderFullName -PathType Container)) {
    throw "A pasta informada nao foi encontrada: '$folderFullName'."
  }
  if (-not $documentType) { throw "FolderOption nao possui um tipo de documento valido." }

  # --- 1. Localizar os arquivos (NDT usa SLDDRW; as demais categorias, PDF) ---
  $searchTimer = [System.Diagnostics.Stopwatch]::StartNew()

  $expectedExtensions =
  if ($OriginalTifOnly) {
    @(".tif")
  }
  elseif ($documentType -ieq "NDT") {
    @(".slddrw")
  }
  elseif ($documentType -in @("XXDA", "XXRE")) {
    @(".doc", ".docx", ".xls", ".xlsx", ".xlsm")
  }
  else {
    @(".pdf")
  }

  $expectedExtensionDescription =
  $expectedExtensions -join ", "

  $documentEntries = @()
  $useDiskSearch = $null -eq $Vault

  # O Vault pode devolver arquivos de subpastas: filtra pelo diretorio exato.
  if ($null -ne $Vault) {
    try {
      $documentEntries = @(
        Search-DcaVaultPdfEntries `
          -Vault $Vault `
          -SearchText "*" `
          -StartFolderPath $folderFullName `
          -OriginalTifOnly:$OriginalTifOnly |
          Where-Object {
          $path = ([string]$_.FullName).Trim()
          $path -and
          $expectedExtensions -icontains [System.IO.Path]::GetExtension($path) -and
          [System.IO.Path]::GetDirectoryName($path) -ieq $folderFullName
        } |
          Sort-Object FullName
      )

      if ($documentEntries.Count -eq 0) {
        $useDiskSearch = $true
        Invoke-DcaDetail {
          Write-Info (
            "O Vault nao retornou arquivos das extensoes " +
            "'$expectedExtensionDescription' diretamente em " +
            "'$folderFullName'. A pasta local sera consultada."
          )
        }
      }
    }
    catch {
      $useDiskSearch = $true
      Write-Warn "Nao foi possivel consultar os arquivos pelo Vault: $($_.Exception.Message) A pasta local sera consultada."
    }
  }

  # Disco: so quando nao ha Vault ou o Vault nao retornou arquivos.
  if ($useDiskSearch) {
    $documentEntries = @(
      Get-ChildItem `
        -LiteralPath $folderFullName `
        -File `
        -Force `
        -ErrorAction SilentlyContinue |
        Where-Object {
        $expectedExtensions -icontains ([string]$_.Extension).Trim()
      } |
        ForEach-Object {
        [PSCustomObject]@{
          Name = [string]$_.Name
          BaseName = ([string]$_.BaseName).Trim()
          FullName = [string]$_.FullName
          Extension = ([string]$_.Extension).Trim()
          DocumentType = $documentType
          TypeDisplayName = [string]$FolderOption.DisplayName
          FromVault = $false
        }
      }
    )
  }

  $searchTimer.Stop()

  # --- 2. Preparar os documentos ---
  $pdmTimer = [System.Diagnostics.Stopwatch]::StartNew()
  $documents = [System.Collections.Generic.List[object]]::new()

  # As funcoes chamadas abaixo leem $Details do escopo chamador;
  # esta copia local silencia so esta leitura.
  $Details = $showItemDetails

  foreach ($entry in $documentEntries) {
    if ($null -eq $entry) { continue }

    $baseName =
    ([string]$entry.BaseName).Trim()

    $fullName =
    ([string]$entry.FullName).Trim()

    if (
      [string]::IsNullOrWhiteSpace($baseName) -or
      [string]::IsNullOrWhiteSpace($fullName)
    ) {
      Invoke-DcaDetail {
        Write-Warn (
          "Uma entrada foi ignorada porque nao possui " +
          "nome base ou caminho completo."
        )
      }

      continue
    }

    $entryExtension =
    [System.IO.Path]::GetExtension($fullName)

    $entryDocumentType =
    $documentType

    $entryDisplayName =
    [string]$FolderOption.DisplayName

    $isWordEntry =
    $entryExtension -in @(".doc", ".docx", ".xls", ".xlsx", ".xlsm")

    if ($isWordEntry) {
      $wordCategory =
      Get-DcaWordCategoryFromPath `
        -Path $fullName

      if ([string]::IsNullOrWhiteSpace($wordCategory)) {
        Invoke-DcaDetail {
          Write-Host (
            " Arquivo Office ignorado por estar fora de XXDA/XXRE: " +
            "'$fullName'."
          ) -ForegroundColor DarkGray
        }

        continue
      }

      if ($wordCategory -ieq "XXDA") {
        $entryDocumentType = "XXDA"
        $entryDisplayName = "XXDA"
      }
      elseif ($wordCategory -ieq "XXRE") {
        $entryDocumentType = "XXRE"
        $entryDisplayName = "XXRE"
      }
      else {
        continue
      }
    }

    $parsedName =
    ConvertFrom-PdfFileName `
      -BaseName $baseName `
      -DocumentType $entryDocumentType

    $document = [PSCustomObject]@{
      File = $entry
      SourceCode = $parsedName.SourceCode
      ClientRevision = [string]$parsedName.ClientRevision
      DocumentTitle = $parsedName.DocumentTitle
      DocumentType = $entryDocumentType
      TypeDisplayName = $entryDisplayName
      CodeParsed = $parsedName.CodeParsed
      PdmState = Get-DcaPdmFileState -Entry $entry # sem Vault, fica vazio
      FolderImport = $true
      SourceFolder = $FolderOption.RelativePath
      CategoryFolder = $FolderOption.CategoryFolder
      TeamcenterItem = $null
      TeamcenterRevision = $null
    }

    # Valores do cartao tem prioridade sobre os extraidos do nome.
    Update-DcaMatchRevisionFromCard -Match $document
    Update-DcaMatchDescriptionFromCard -Match $document

    $documents.Add($document)
  }

  $pdmTimer.Stop()
  $folderTotalTimer.Stop()

    if ($documents.Count -eq 0) {
    Invoke-DcaDetail {
      Write-Info (
        "Nenhum arquivo das extensoes '$expectedExtensionDescription' " +
        "foi encontrado diretamente na pasta '$folderFullName'."
      )
    }
  }

  # --- 3. Registrar e acumular os tempos (resumo final com varias pastas) ---
  $script:DcaLastFolderTiming = [PSCustomObject]@{
    FolderPath = $folderFullName
    SearchSeconds = [Math]::Round($searchTimer.Elapsed.TotalSeconds, 2)
    PdmReadSeconds = [Math]::Round($pdmTimer.Elapsed.TotalSeconds, 2)
    TotalSeconds = [Math]::Round($folderTotalTimer.Elapsed.TotalSeconds, 2)
    DocumentCount = $documents.Count
    AverageMilliseconds = if ($documents.Count -gt 0) {
      [Math]::Round($pdmTimer.Elapsed.TotalMilliseconds / $documents.Count, 0)
    } else { 0 }
  }

  $script:DcaFolderSearchTotalSeconds += [double]$script:DcaLastFolderTiming.SearchSeconds
  $script:DcaFolderPdmReadTotalSeconds += [double]$script:DcaLastFolderTiming.PdmReadSeconds
  $script:DcaFolderTotalSeconds += [double]$script:DcaLastFolderTiming.TotalSeconds
  $script:DcaFolderLoadCount++
  $script:DcaFolderDocumentCount += [int]$script:DcaLastFolderTiming.DocumentCount

  return $documents.ToArray()
}
