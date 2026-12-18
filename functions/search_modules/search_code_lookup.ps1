# ============================================================
# PESQUISA E SELECAO POR CODIGO
# ============================================================
# Pesquisa PDFs (e SLDDRW de Folhas NDT) pelo codigo informado nas
# categorias DCA permitidas. A API do Vault tem prioridade (acha
# arquivos fora do cache local); sem ela, usa o sistema de arquivos.
# Para cada resultado: interpreta o nome, identifica codigo e revisao,
# consulta o estado no PDM, complementa revisao/descricao pelo cartao
# e apresenta os resultados para selecao.
# ============================================================

# Verdadeiro quando algum segmento do caminho e igual a $Segment.
function Test-DcaPathSegment {
  param([string]$Path, [string]$Segment)

  if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
  return @($Path -split '[\\/]' | Where-Object { $_.Trim() -ieq $Segment }).Count -gt 0
}
# Retorna XXDA ou XXRE quando o caminho estiver dentro de uma dessas
# duas pastas. FP - XXRE Dimensional nao e classificado por esta funcao.
function Get-DcaWordCategoryFromPath {
  param([string]$Path)

  if ([string]::IsNullOrWhiteSpace($Path)) {
    return $null
  }

  $segments = @(
    $Path -split '[\\/]' |
      ForEach-Object { ([string]$_).Trim() } |
      Where-Object { $_ }
  )

  if (@($segments | Where-Object { $_ -ieq "XXDA" }).Count -gt 0) {
    return "XXDA"
  }

  if (@($segments | Where-Object { $_ -ieq "XXRE" }).Count -gt 0) {
    return "XXRE"
  }

  return $null
}

function Test-DcaWordPathAllowed {
  param([string]$Path)

  return -not [string]::IsNullOrWhiteSpace(
    [string](Get-DcaWordCategoryFromPath -Path $Path)
  )
}

# Converte a selecao digitada (1,3-5 | T | T-2,5) em numeros ordenados.
# Retorna $null (apos avisar) quando a selecao e invalida.
function ConvertFrom-DcaSelectionText {
  param([string]$Text, [int]$Count)

  $selected = [System.Collections.Generic.SortedSet[int]]::new()
  $excludeMode = $false
  $valuesText = $Text

  if ($Text -match '(?i)^(T|TODOS)\s*-\s*(.+)$') {
    # T-2,5: comeca com todos e remove os informados.
    $excludeMode = $true
    $valuesText = $Matches[2].Trim()
    $selected.UnionWith([int[]](1..$Count))
  }
  elseif ($Text -ieq "T" -or $Text -ieq "TODOS") {
    $selected.UnionWith([int[]](1..$Count))
    return , $selected
  }

  $parsed = [System.Collections.Generic.SortedSet[int]]::new()

  foreach ($part in ($valuesText -split ",")) {
    $part = $part.Trim()
    if (-not $part) { continue }

    # Intervalo 1-5 (em T-2-4, significa todos, exceto 2, 3 e 4).
    if ($part -match '^(?<Start>\d+)\s*-\s*(?<End>\d+)$') {
      $start = [int]$Matches["Start"]
      $end = [int]$Matches["End"]

      if ($start -lt 1 -or $end -gt $Count -or $start -gt $end) {
        Write-Warn "Intervalo invalido: '$part'. Use valores entre 1 e $Count."
        return $null
      }
      foreach ($n in $start..$end) { $null = $parsed.Add($n) }
      continue
    }

    $number = 0
    if (-not [int]::TryParse($part, [ref]$number) -or $number -lt 1 -or $number -gt $Count) {
      Write-Warn "Selecao invalida: '$part'. Digite numeros entre 1 e $Count."
      return $null
    }
    $null = $parsed.Add($number)
  }

  if ($excludeMode) { $selected.ExceptWith($parsed) } else { $selected.UnionWith($parsed) }
  return , $selected
}

# Nomes das variaveis do cartao usadas na pesquisa por codigo.
function Get-DcaCardCodeVariableNames {
  $configured = [string][Environment]::GetEnvironmentVariable("DCA_PDM_VAR_SEARCH_CODES")
  if ([string]::IsNullOrWhiteSpace($configured)) { $configured = "NE_Cod|FP_Num|DE_CodDes" }

  return @(
    $configured -split '[|;]' |
      ForEach-Object { ([string]$_).Trim() } |
      Where-Object { $_ }
  )
}

# Pesquisa no vault pelo VALOR de variaveis do cartao (uma pesquisa por variavel).
# Retorna entradas no mesmo formato das pesquisas por nome.
function Search-DcaVaultEntriesByCardCode {
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Vault,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SearchText,
    [Parameter(Mandatory)][string[]]$VariableNames,
    [switch]$Exact,
    [switch]$OriginalTifOnly
  )

  # * e ? viram curingas SQL; sem curinga, a pesquisa e parcial.
  $likeText = ($SearchText.Trim() -replace '\*', '%' -replace '\?', '_')
  if (-not $Exact -and $likeText -notmatch '%') { $likeText = "%$likeText%" }

  $allowedExtensions = @(".pdf", ".doc", ".docx", ".xls", ".xlsx", ".slddrw")
  if ($OriginalTifOnly) {
    $allowedExtensions = @(".tif")
  }
  $excludedFolders = @(
    ([string][Environment]::GetEnvironmentVariable("DCA_EXCLUDED_FOLDERS")) -split '\|' |
      ForEach-Object { $_.Trim() } |
      Where-Object { $_ }
  )

  $entries = [System.Collections.Generic.List[object]]::new()
  $knownPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

  foreach ($variableName in $VariableNames) {
    try {
      $search = $Vault.CreateSearch()
      $search.Clear()
      $search.StartFolderID = 0
      $search.Recursive = $true
      $search.FindFiles = $true
      $search.FindFolders = $false
      $search.AddVariable($variableName, $likeText)

      $result = $search.GetFirstResult()
      $found = 0
      while ($null -ne $result) {
        $fullName = ([string]$result.Path).Trim()
        $extension = [System.IO.Path]::GetExtension($fullName)

        $skip = (-not $fullName) -or
        ($allowedExtensions -notcontains $extension.ToLowerInvariant()) -or
        ($OriginalTifOnly -and -not (Test-DcaPathSegment -Path $fullName -Segment "Desenhos Originais")) -or
        # SLDDRW so interessa dentro de "Folhas NDT".
        ($extension -ieq ".slddrw" -and -not (Test-DcaPathSegment $fullName "Folhas NDT")) -or
        (@($excludedFolders | Where-Object { Test-DcaPathSegment $fullName $_ }).Count -gt 0)

        if (-not $skip -and $knownPaths.Add($fullName)) {
          $found++
          $entries.Add([PSCustomObject]@{
              Name = [System.IO.Path]::GetFileName($fullName)
              BaseName = [System.IO.Path]::GetFileNameWithoutExtension($fullName)
              FullName = $fullName
              Extension = $extension
              FromVault = $true
              MatchedByCard = $true
              MatchedVariable = $variableName
          })
        }
        $result = $search.GetNextResult()
      }

      Invoke-DcaDetail { Write-Host "  Cartao '$variableName' ~ '$likeText': $found arquivo(s)" -ForegroundColor DarkGray }
    }
    catch {
      Invoke-DcaDetail {
        Write-Warn "Pesquisa pela variavel '$variableName' falhou: $($_.Exception.GetBaseException().Message)"
      }
    }
  }

  return $entries.ToArray()
}

function Get-DcaCardCodeVariableNames {
  $configured = [string]$env:DCA_PDM_VAR_SEARCH_CODES
  if ([string]::IsNullOrWhiteSpace($configured)) { $configured = "NE_Cod|FP_Num|DE_CodDes" }

  return @(
    $configured -split '[|;]' |
      ForEach-Object { ([string]$_).Trim() } |
      Where-Object { $_ }
  )
}

# Confere o valor REAL da variavel do cartao que gerou o resultado.
function Test-DcaCardCodeValueMatch {
  param($Entry, [string]$SearchText, [bool]$UsesWildcard)

  $variableName = ([string]$Entry.MatchedVariable).Trim()
  if (-not $variableName) { return $false }

  $value = ([string](Get-DcaPdmVariableValue -Entry $Entry -VariableNames @($variableName))).Trim()
  if (-not $value) { return $false }

  if ($UsesWildcard) { return ($value -like $SearchText) }
  return ($value -ieq $SearchText)
}

# Codigo de Word de XXDA/XXRE: "DCARE-007 RELATORIO..." -> "DCARE-007".
function Get-DcaWordCodeFromBaseName {
  param([string]$BaseName)

  $text = ([string]$BaseName).Trim()
  $hyphenPattern = '^(?<Code>[A-Z0-9]+(?:-[A-Z0-9]+)*)\s*-\s*(?<Number>\d+[A-Z0-9]*)'
  $spacePattern = '^(?<Code>[A-Z0-9]+(?:-[A-Z0-9]+)*)\s+(?<Number>\d+)'

  $matched = $text -match $hyphenPattern
  if (-not $matched) {
    $matched = $text -match $spacePattern
  }

  if ($matched) {
    return ("{0}-{1}" -f $Matches["Code"], $Matches["Number"]).ToUpperInvariant()
  }
  return $null
}

function Select-DcaPdfByCode {
  param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$FolderPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Code,
    [System.Collections.Generic.HashSet[string]]$PreviouslySelectedPaths,
    [switch]$ExportAll,
    [switch]$RecoverData,
    [switch]$OriginalTifOnly,
    [switch]$XXREDimensionalOnly
  )

  # --- 1. Raiz e codigo de pesquisa ---
  if (-not (Test-Path -LiteralPath $FolderPath -PathType Container)) {
    throw "Vault DCA nao encontrado em '$FolderPath'."
  }

  $searchText = $Code.Trim()
  if (-not $searchText) { throw "O codigo de pesquisa ficou vazio." }

  # Sem curinga: busca EXATA pelo codigo. Com * ou ?: busca por curinga.
  $usesWildcard = [bool]($searchText -match '[*?]')
  $searchPattern = $searchText

  Write-AnimatedLine ""
  Write-Info "Pesquisando todas as correspondencias de: [$searchText]"

  # --- 2. Pasta de documentacao ---
  $rootFolders = @(Get-ChildItem -LiteralPath $FolderPath -Directory -Force -ErrorAction Stop)
  $documentationFolder = $rootFolders | Where-Object { $_.Name -like "Documenta*" } | Select-Object -First 1

  if ($null -eq $documentationFolder) {
    throw (
      "A pasta de documentacao nao foi encontrada em '$FolderPath'. " +
      "Pastas visiveis: " + (($rootFolders | ForEach-Object { $_.Name }) -join ", ")
    )
  }
  Write-Info "Pasta de documentacao localizada."

  # --- 3. Categorias permitidas ---
  $categoryDefinitions = @(
    @{
      FolderName = "Desenhos Originais"
      DocumentType = "Original"
      DisplayName = "DCA Desenho Original"
    }
    @{
      FolderName = "FP - Ficha de Processo (PDF)"
      DocumentType = "Processo"
      DisplayName = "DCA Processo"
    }
    @{
      FolderName = "FP - Ficha de Processo"
      DocumentType = "NDT"
      DisplayName = "GD5_DCA_NDT"
      RequiredPathSegment = "Folhas NDT"
      AllowedExtension = ".slddrw"
    }
    @{
      FolderName = "Normas Externas"
      DocumentType = "NormaExterna"
      DisplayName = "DCA Norma Externa"
    }
    @{
      FolderName = "FP - XXRE Dimensional"
      DocumentType = "DatasetOnly"
      DisplayName = "XXRE Dimensional - somente Dataset"
    }
    @{
      FolderName = "XXDA"
      DocumentType = "XXDA"
      DisplayName = "XXDA"
      WordOnly = $false
    }
    @{
      FolderName = "XXRE"
      DocumentType = "XXRE"
      DisplayName = "XXRE"
      WordOnly = $false
    }
  )
  if ($OriginalTifOnly) {
    $categoryDefinitions = @(
      $categoryDefinitions |
        Where-Object { $_.DocumentType -eq "Original" }
    )
  }
  elseif ($XXREDimensionalOnly) {
    $categoryDefinitions = @(
      $categoryDefinitions |
        Where-Object { $_.FolderName -ieq "FP - XXRE Dimensional" }
    )
  }

  $documentationSubfolders = @(Get-ChildItem -LiteralPath $documentationFolder.FullName -Directory -Force -ErrorAction Stop)

  $searchFolders = foreach ($category in $categoryDefinitions) {
    $categoryFolder = $documentationSubfolders |
      Where-Object { $_.Name.Trim() -ieq $category.FolderName } |
      Select-Object -First 1

    if ($null -eq $categoryFolder) {
      Invoke-DcaDetail { Write-Warn "Pasta nao encontrada: $($category.FolderName)" }
      continue
    }

    [PSCustomObject]@{
      DirectoryPath = $categoryFolder.FullName
      DocumentType = $category.DocumentType
      DisplayName = $category.DisplayName
      RequiredPathSegment = ([string]$category.RequiredPathSegment).Trim()
      AllowedExtension = ([string]$category.AllowedExtension).Trim()
      WordOnly = [bool]$category.WordOnly
    }
  }
  $searchFolders = @($searchFolders)

  if ($searchFolders.Count -eq 0) {
    throw (
      "Nenhuma pasta permitida foi encontrada em '$($documentationFolder.FullName)'. " +
      "Pastas visiveis: " + (($documentationSubfolders | ForEach-Object { $_.Name }) -join ", ")
    )
  }

  # --- 4. API do PDM primeiro (nome do arquivo + variaveis do cartao) ---
  $matchingFiles = [System.Collections.Generic.List[object]]::new()
  $knownPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
  $cardMatchedPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

  $apiEntries = $null
  $vault = Get-DcaVault

  if ($null -ne $vault) {
    Write-Info "Consultando o vault..."
    try {
      $nameEntries = @(
        Search-DcaVaultPdfEntries `
          -Vault $vault `
          -SearchText $searchPattern `
          -OriginalTifOnly:$OriginalTifOnly
      )

      $cardEntries = @()
      try {
        $cardEntries = @(
          Search-DcaVaultEntriesByCardCode -Vault $vault -SearchText $searchPattern `
            -VariableNames (Get-DcaCardCodeVariableNames) -Exact:(-not $usesWildcard) `
            -OriginalTifOnly:$OriginalTifOnly
        )
      }
      catch {
        Invoke-DcaDetail { Write-Warn "Pesquisa pelo cartao falhou: $($_.Exception.GetBaseException().Message)" }
      }

      # Uniao por caminho; o que veio do cartao fica marcado.
      $merged = [System.Collections.Generic.List[object]]::new()
      $mergedPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

      foreach ($entry in $nameEntries) {
        if ($mergedPaths.Add([string]$entry.FullName)) { $merged.Add($entry) }
      }
      foreach ($entry in $cardEntries) {
        # O Vault pode devolver arquivos sem o codigo no cartao: confere o valor real.
        if (-not (Test-DcaCardCodeValueMatch -Entry $entry -SearchText $searchPattern -UsesWildcard $usesWildcard)) { continue }
        $null = $cardMatchedPaths.Add([string]$entry.FullName)
        if ($mergedPaths.Add([string]$entry.FullName)) { $merged.Add($entry) }
      }

      $apiEntries = @($merged)
      Write-Info "Resultados retornados pelo Vault: $($apiEntries.Count) (nome: $($nameEntries.Count), cartao: $($cardEntries.Count))"

    }
    catch {
      Write-Warn "A busca pela API do PDM falhou: $($_.Exception.Message) Usando o sistema de arquivos."
      $apiEntries = $null
    }
  }

  # --- 5. Pesquisar em cada categoria ---
  foreach ($searchFolder in $searchFolders) {

    if ($null -ne $apiEntries) {
      $categoryPrefix = $searchFolder.DirectoryPath.TrimEnd($separator) + $separator
      $segment = $searchFolder.RequiredPathSegment
      $extension = $searchFolder.AllowedExtension

      $pdfEntries = @(
        $apiEntries |
          Where-Object {
          $fullName = [string]$_.FullName
          $fileExtension = [System.IO.Path]::GetExtension($fullName)
          $isWordFile = (
            $fileExtension -ieq ".doc" -or
            $fileExtension -ieq ".docx"
          )

          $fullName -and
          $fullName.StartsWith(
            $categoryPrefix,
            [System.StringComparison]::OrdinalIgnoreCase
          ) -and
          (
            -not $segment -or
            (Test-DcaPathSegment -Path $fullName -Segment $segment)
          ) -and
          (
            -not $extension -or
            $fileExtension -ieq $extension
          ) -and
          (
            -not $searchFolder.WordOnly -or
            $isWordFile
          )
        } |
          Sort-Object FullName
      )
    }
    else {
      Write-Info ("Consultando {0}..." -f $searchFolder.DisplayName)

      if ($searchFolder.DocumentType -ieq "NDT") {
        # NDT: desenhos SLDDRW dentro de pastas "Folhas NDT".
        $pdfEntries = @(
          Get-ChildItem -LiteralPath $searchFolder.DirectoryPath -Filter "*.slddrw" -File -Recurse -Force `
            -ErrorAction SilentlyContinue |
            Where-Object { Test-DcaPathSegment $_.FullName "Folhas NDT" } |
            Sort-Object FullName |
            ForEach-Object {
            [PSCustomObject]@{
              Name = [string]$_.Name
              BaseName = [System.IO.Path]::GetFileNameWithoutExtension($_.Name)
              FullName = [string]$_.FullName
              Extension = ".slddrw"
              DocumentType = "NDT"
              TypeDisplayName = "GD5_DCA_NDT"
              IsNdt = $true
              FromVault = $false
            }
          }
        )
      }
      else {
        $pdfEntries = @(
          Get-DcaDiskPdfEntries `
            -FolderPath $searchFolder.DirectoryPath `
            -OriginalTifOnly:$OriginalTifOnly |
            Where-Object {
            $fileExtension = [System.IO.Path]::GetExtension(
              [string]$_.FullName
            )

            $isWordFile = (
              $fileExtension -ieq ".doc" -or
              $fileExtension -ieq ".docx"
            )

            -not $searchFolder.WordOnly -or $isWordFile
          } |
            Sort-Object FullName
        )
      }
    }

    if ($pdfEntries.Count -eq 0 -and $null -eq $apiEntries) {
      Write-Warn "Nenhum documento em disco e a API do PDM nao foi usada. O conteudo pode existir so no servidor do PDM."
    }

    foreach ($pdfEntry in $pdfEntries) {
      $entryFullName = [string]$pdfEntry.FullName
      $entryDocumentType = [string]$searchFolder.DocumentType
      $entryDisplayName = [string]$searchFolder.DisplayName

      # Quando a pesquisa do Vault ja classificou a entrada,
      # preserva o tipo especifico, por exemplo XXDA ou XXRE.
      if (
        $pdfEntry.PSObject.Properties["DocumentType"] -and
        -not [string]::IsNullOrWhiteSpace([string]$pdfEntry.DocumentType)
      ) {
        $entryDocumentType = [string]$pdfEntry.DocumentType
      }

      if (
        $pdfEntry.PSObject.Properties["TypeDisplayName"] -and
        -not [string]::IsNullOrWhiteSpace([string]$pdfEntry.TypeDisplayName)
      ) {
        $entryDisplayName = [string]$pdfEntry.TypeDisplayName
      }

      # Folha NDT identificada pelo caminho, em qualquer categoria.
      if (Test-DcaPathSegment $entryFullName "Folhas NDT") {
        $entryDocumentType = "NDT"
        $entryDisplayName = "GD5_DCA_NDT"
        Invoke-DcaDetail { Write-Host "  Folha NDT identificada pelo caminho: $entryFullName" -ForegroundColor DarkGray }
      }

      $parsedName = ConvertFrom-PdfFileName -BaseName $pdfEntry.BaseName -DocumentType $entryDocumentType

      # Word de XXDA/XXRE: o codigo e so o inicio do nome do arquivo.
      $codeToCompare = [string]$parsedName.SourceCode
      if (-not [string]::IsNullOrWhiteSpace([string](Get-DcaWordCategoryFromPath -Path $entryFullName))) {
        $wordCode = Get-DcaWordCodeFromBaseName -BaseName $pdfEntry.BaseName
        if ($wordCode) { $codeToCompare = $wordCode }
      }

      $isXxreDimensional = (
        $searchFolder.DocumentType -eq "DatasetOnly" -and
        $searchFolder.DisplayName -like "XXRE Dimensional*"
      )

      $isMatch = $cardMatchedPaths.Contains($entryFullName)
      if (-not $isMatch -and $isXxreDimensional -and -not $usesWildcard) {
        $codeBoundaryPattern = '^{0}(?=$|[\s\[\]_.(]|-\s)' -f [regex]::Escape($searchPattern)
        $isMatch = (
          $pdfEntry.BaseName -match $codeBoundaryPattern -or
          $codeToCompare -ieq $searchPattern
        )
      }
      elseif (-not $isMatch) {
        $isMatch = Test-DcaCodeMatch `
          -BaseName $pdfEntry.BaseName -ParsedCode $codeToCompare `
          -Pattern $searchPattern -UsesWildcard $usesWildcard
      }

      if (-not $isMatch) { continue }

      # Um resultado por caminho completo.
      if (-not $entryFullName -or -not $knownPaths.Add($entryFullName)) { continue }

      $matchingFiles.Add([PSCustomObject]@{
          File = $pdfEntry
          FileExtension = [System.IO.Path]::GetExtension($entryFullName)
          SourceCode = $parsedName.SourceCode
          ClientRevision = [string]$parsedName.ClientRevision
          DocumentTitle = $parsedName.DocumentTitle
          DocumentType = $entryDocumentType
          TypeDisplayName = $entryDisplayName
          CodeParsed = $parsedName.CodeParsed
          NdtSheetType = [string]$parsedName.NdtSheetType
          FolderImport = $false
          PdmState = Get-DcaPdmFileState -Entry $pdfEntry
          TeamcenterItem = $null
          TeamcenterRevision = $null
          NameRevision = [string]$parsedName.ClientRevision
          RevisionWarning = ""
      })
    }
  }

  # Revisao e descricao do cartao substituem as do nome do arquivo.
  foreach ($matchingFile in $matchingFiles) {
    Update-DcaMatchRevisionFromCard -Match $matchingFile
    Update-DcaMatchDescriptionFromCard -Match $matchingFile

    $nameRevision = ([string]$matchingFile.NameRevision).Trim().ToUpperInvariant()
    $cardRevision = ([string]$matchingFile.ClientRevision).Trim().ToUpperInvariant()

    # Compara sem hifens, para "B-2" e "B2" nao gerarem aviso falso.
    if ($matchingFile.DocumentType -in @("Processo", "DatasetOnly") -and
      $nameRevision -and $cardRevision -and
      ($nameRevision -replace '-', '') -ne ($cardRevision -replace '-', '')) {
      $matchingFile.RevisionWarning =
      "revisao do nome ($nameRevision) difere do cartao ($cardRevision); sera usada a do cartao"
    }
  }

  if ($RecoverData) {
    $filteredMatchingFiles = [System.Collections.Generic.List[object]]::new()

    foreach ($matchingFile in $matchingFiles) {
      $documentType = ([string]$matchingFile.DocumentType).Trim()
      $fullName = ([string]$matchingFile.File.FullName).Trim()

      if (
        $documentType -ieq "Original" -and
        (
          (Test-DcaPathSegment -Path $fullName -Segment "ELEB") -or
          (Test-DcaPathSegment -Path $fullName -Segment "HAMILTON")
        )
      ) {
        $filteredMatchingFiles.Add($matchingFile)
      }
    }

    $matchingFiles = $filteredMatchingFiles
  }

  [int]$matchCount = $matchingFiles.Count
  if ($matchCount -eq 0) { return @() }
  # Numeros (a partir de 1) dos resultados ja escolhidos em pesquisas anteriores.
  $previousNumbers = [System.Collections.Generic.HashSet[int]]::new()
  if ($null -ne $PreviouslySelectedPaths) {
    for ($i = 0; $i -lt $matchCount; $i++) {
      $previousPath = ([string]$matchingFiles[$i].File.FullName).Trim()
      if ($previousPath -and $PreviouslySelectedPaths.Contains($previousPath)) { $null = $previousNumbers.Add($i + 1) }
    }
  }

  if ($RecoverData) {
    Write-Success "$matchCount desenho(s) original(is) de ELEB/HAMILTON encontrados; todos serao processados."
    return $matchingFiles.ToArray()
  }

  # --- 6. Exibir os resultados ---
  $script:SearchResultDelayMilliseconds = if ($matchCount -gt 3) { 20 } else { 30 }

  Write-SearchResultLine ""
  Write-SearchResultLine ("  Resultados da busca ({0} encontrado(s))" -f $matchCount) -Color White
  Write-SearchResultLine ("  Pesquisa: {0}" -f $searchPattern) -Color Gray
  Write-SearchResultLine ("  " + ("-" * 72)) -Color DarkGray

  for ($index = 0; $index -lt $matchCount; $index++) {
    $number = $index + 1
    $match = $matchingFiles[$index]
    $chosenBefore = $previousNumbers.Contains($number)

    $revisionDisplay = if ([string]::IsNullOrWhiteSpace([string]$match.ClientRevision)) { "nao informada" } else { [string]$match.ClientRevision }
    $nameDisplay = if ([string]::IsNullOrWhiteSpace([string]$match.DocumentTitle)) { "nao informado" } else { [string]$match.DocumentTitle }
    $stateDisplay = if ([string]::IsNullOrWhiteSpace([string]$match.PdmState)) { "nao informado" } else { [string]$match.PdmState }

    $stateColor = switch ($stateDisplay) {
      "Aprovado"   { "Green" }
      "Obsoleto"   { "Red" }
      "Verificado" { "Cyan" }
      default { "Yellow" }
    }

    # O que ja foi escolhido antes aparece todo em cinza.
    $headerColor = "White"
    $textColor = "Gray"
    if ($chosenBefore) { $headerColor = $textColor = $stateColor = "DarkGray" }

    $headerText = "  [{0}] {1}" -f $number, $match.SourceCode
    if ($chosenBefore) { $headerText += "  (escolhido anteriormente)" }

    Write-SearchResultLine $headerText -Color $headerColor
    Write-SearchResultLine ("       Nome:    {0}" -f $nameDisplay) -Color $textColor
    Write-SearchResultLine ("       Tipo:    {0}" -f $match.TypeDisplayName) -Color $textColor
    Write-SearchResultLine ("       Revisao: {0}" -f $revisionDisplay) -Color $textColor
    Write-SearchResultLine ("       Estado:  {0}" -f $stateDisplay) -Color $stateColor

    # Pasta do item, relativa a raiz do DCA.
    $itemFolder = [string](Split-Path -Path ([string]$match.File.FullName) -Parent)
    $rootPrefix = $FolderPath.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    if ($itemFolder.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
      $itemFolder = $itemFolder.Substring($rootPrefix.Length)
    }
    Write-SearchResultLine ("       Pasta:   {0}" -f $itemFolder) -Color $textColor

    if (-not [string]::IsNullOrWhiteSpace([string]$match.RevisionWarning)) {
      Write-SearchResultLine ("       Aviso:   {0}" -f $match.RevisionWarning) -Color Yellow
    }

    Invoke-DcaDetail {
      Write-SearchResultLine ("       Arquivo: {0}" -f $match.File.Name) -Color DarkGray
      if ($match.DocumentType -ieq "NDT" -and -not [string]::IsNullOrWhiteSpace([string]$match.NdtSheetType)) {
        Write-SearchResultLine ("       Folha:   {0}" -f $match.NdtSheetType) -Color DarkGray
      }
      Write-SearchResultLine ("       Local:   {0}" -f $match.File.FullName) -Color DarkGray
    }

    Write-SearchResultLine ""
  }

  if ($ExportAll) {
    Write-Success "Todos os $matchCount resultado(s) foram incluidos na exportacao."
    return $matchingFiles.ToArray()
  }

  # --- 7. Selecao ---
  # Um unico resultado dispensa a selecao manual.
  if ($matchCount -eq 1) {
    if (-not $previousNumbers.Contains(1)) {
      Write-Success "O unico documento encontrado foi selecionado automaticamente."
    }
    return $matchingFiles[0]
  }

  # Tudo ja escolhido antes: o fluxo principal ignora cada um com um aviso.
  if ($previousNumbers.Count -eq $matchCount) {
    Write-Warn "Todos os documentos desta pesquisa ja foram escolhidos anteriormente."
    return $matchingFiles.ToArray()
  }

  # Repete a pergunta ate haver uma selecao valida.
  while ($true) {
    $selectionText = ([string](Read-Host (
          "Digite numeros, intervalos, T para todos ou T-2,5 para excluir resultados"
    ))).Trim()

    if (-not $selectionText) {
      Write-Warn "Nenhum numero foi informado."
      continue
    }

    $selectedNumbers = ConvertFrom-DcaSelectionText -Text $selectionText -Count $matchCount
    if ($null -eq $selectedNumbers) { continue }

    # T e T-x pulam o que ja foi escolhido; numeros em cinza digitados tambem sao ignorados.
    $alreadyChosen = @($selectedNumbers | Where-Object { $previousNumbers.Contains($_) })
    if ($alreadyChosen.Count -gt 0) {
      Write-Warn (
        "Ja escolhido(s) anteriormente e ignorado(s): " +
        (($alreadyChosen | ForEach-Object { "[$_]" }) -join ", ")
      )
      $selectedNumbers.ExceptWith([int[]]$alreadyChosen)
    }

    if ($selectedNumbers.Count -eq 0) {
      Write-Warn "Nenhum resultado valido foi selecionado."
      continue
    }

    Write-AnimatedLine ""

    $selectedFiles = foreach ($selectedNumber in $selectedNumbers) {
      $selectedFile = $matchingFiles[$selectedNumber - 1]
      Write-Success "Documento selecionado [$selectedNumber]: $($selectedFile.File.Name)"
      Invoke-DcaDetail { Write-Info "Local: $($selectedFile.File.FullName)" }
      $selectedFile
    }

    return @($selectedFiles)
  }
}
