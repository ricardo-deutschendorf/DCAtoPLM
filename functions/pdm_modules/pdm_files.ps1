# ============================================================
# PESQUISA E DISPONIBILIZACAO DOS PDFS
# ============================================================
#   1. pesquisa PDFs (e SLDDRW em "Folhas NDT") pelo indice do Vault;
#   2. pesquisa PDFs no sistema de arquivos (alternativa);
#   3. garante uma copia local do PDF e valida o caminho.
# A pesquisa pelo Vault tem prioridade; o disco e a alternativa.
# ============================================================
function Get-DcaExcludedFolderNames {
  $raw = [string]$env:DCA_EXCLUDED_FOLDERS
  if ([string]::IsNullOrWhiteSpace($raw)) { $raw = "AEL" }

  return @(
    $raw -split '[|;,]' |
      ForEach-Object { ([string]$_).Trim() } |
      Where-Object { $_ }
  )
}

function Test-DcaExcludedFolderPath {
  # Verdadeiro quando alguma pasta do caminho tem exatamente um dos nomes excluidos.
  param([string]$Path)

  $segments = @(([string]$Path) -split '[\\/]' | ForEach-Object { $_.Trim() })

  foreach ($name in Get-DcaExcludedFolderNames) {
    if (@($segments | Where-Object { $_ -ieq $name -or $_ -like "$name *" -or $_ -like "$name-*" }).Count -gt 0) { return $true }
  }
  return $false
}

function Search-DcaVaultPdfEntries {
  # Com StartFolderPath, a pesquisa comeca nessa pasta (a EdmLib pode incluir subpastas).
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Vault,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SearchText,
    [string]$StartFolderPath,
    [string]$CardVariable,
    [switch]$OriginalTifOnly
  )
  $text = $SearchText.Trim()
  if (-not $text) { throw "O texto da pesquisa no Vault ficou vazio." }

  # O PDM usa curingas SQL (% e _); o DCAtoPLM usa * e ?.
  # Sem curinga, faz pesquisa parcial pelo texto.
  $likePattern = $text.Replace("*", "%").Replace("?", "_")
  if ($likePattern -notmatch "[%_]") { $likePattern = "%$likePattern%" }

  $search = $Vault.CreateSearch()
  if ($null -eq $search) { throw "A API do PDM nao retornou um objeto de pesquisa." }

    $cardVariable = ([string]$CardVariable).Trim()
  if ($cardVariable) {
    # Pesquisa pelo valor da variavel do cartao, em vez do nome do arquivo.
    $search.AddVariable($cardVariable, $likePattern)
  }
  else {
    $search.FileName = $likePattern
  }
  $search.FindHistoricStates = $false # sem versoes historicas

  $startPath = ([string]$StartFolderPath).Trim()
  if ($startPath) {
    $startFolder = $Vault.GetFolderFromPath($startPath)
    if ($null -eq $startFolder) { throw "A pasta nao foi encontrada pela API do PDM: '$startPath'." }
    $search.StartFolderID = [int]$startFolder.ID
  }

  $entries = [System.Collections.Generic.List[object]]::new()
  $result = $search.GetFirstResult()

  while ($null -ne $result) {
    $name = ([string]$result.Name).Trim()
    $fullName = ([string]$result.Path).Trim()

    # Ignora pastas configuradas, por exemplo AEL.
    if (Test-DcaExcludedFolderPath -Path $fullName) {
      $result = $search.GetNextResult()
      continue
    }

    $extension = [System.IO.Path]::GetExtension($name)
    $isPdf = $extension -ieq ".pdf"
    $isOriginalTif = (
      $OriginalTifOnly -and
      $extension -ieq ".tif" -and
      (Test-DcaPathSegment -Path $fullName -Segment "Desenhos Originais")
    )
    $isDrawing = $extension -ieq ".slddrw"
    $isWord = $extension -in @(".doc", ".docx")
    $isExcel = $extension -in @(".xls", ".xlsx", ".xlsm")
    $isOffice = $isWord -or $isExcel

    # SLDDRW so vale dentro de uma pasta chamada Folhas NDT.
    $inNdtFolder = [bool]$fullName -and (
      @(
        $fullName -split '[\\/]' |
          Where-Object {
          ([string]$_).Trim() -ieq "Folhas NDT"
        }
      ).Count -gt 0
    )

    # Word so vale dentro das pastas exatas XXDA ou XXRE.
    $wordCategory = if ($isOffice) {
      Get-DcaWordCategoryFromPath -Path $fullName
    }
    else {
      $null
    }

    $isAllowedWord = (
      $isOffice -and
      -not [string]::IsNullOrWhiteSpace($wordCategory)
    )

    $allowed =
    if ($OriginalTifOnly) {
      $isOriginalTif
    }
    else {
      $isPdf -or
      ($isDrawing -and $inNdtFolder) -or
      $isAllowedWord
    }

    if ($isOffice) {
      Invoke-DcaDetail {
        Write-Host "  Arquivo Office localizado pelo Vault:" -ForegroundColor Cyan
        Write-Host "    Nome:      '$name'" -ForegroundColor DarkGray
        Write-Host "    Extensao:  '$extension'" -ForegroundColor DarkGray
        Write-Host "    Caminho:   '$fullName'" -ForegroundColor DarkGray
        Write-Host "    Categoria: '$wordCategory'" -ForegroundColor DarkGray
        Write-Host "    Permitido: '$isAllowedWord'" -ForegroundColor DarkGray
      }
    }

    $allowed =
    if ($OriginalTifOnly) {
      $isOriginalTif
    }
    else {
      $isPdf -or
      ($isDrawing -and $inNdtFolder) -or
      $isAllowedWord
    }

    if ($allowed -and $fullName) {
      $documentType = $null
      $typeDisplayName = $null

      if ($isOriginalTif) {
        $documentType = "Original"
        $typeDisplayName = "DCA Desenho Original - TIF"
      }
      elseif ($isDrawing) {
        $documentType = "NDT"
        $typeDisplayName = "GD5_DCA_NDT"
      }
      elseif ($isOffice -and $wordCategory -ieq "XXDA") {
        $documentType = "XXDA"
        $typeDisplayName = "XXDA"
      }
      elseif ($isOffice -and $wordCategory -ieq "XXRE") {
        $documentType = "XXRE"
        $typeDisplayName = "XXRE"
      }

      $entries.Add([PSCustomObject]@{
          Name = $name
          BaseName = ([string][System.IO.Path]::GetFileNameWithoutExtension($name)).Trim()
          FullName = $fullName
          Extension = $extension
          DocumentType = $documentType
          TypeDisplayName = $typeDisplayName
          IsNdt = [bool]$isDrawing
          IsWord = [bool]$isWord
          IsExcel = [bool]$isExcel
          FromVault = $true
      })
    }
    elseif ($allowed) {
      Invoke-DcaDetail {
        Write-Host (
          "  Resultado do Vault ignorado por nao possuir caminho: '$name'."
        ) -ForegroundColor DarkGray
      }
    }

    $result = $search.GetNextResult()
  }

  return $entries.ToArray()
}

function Get-DcaDiskPdfEntries {
  # Pesquisa recursiva de PDFs e de arquivos Word autorizados.
  #
  # PDF:
  #   aceito nas categorias DCA atuais.
  #
  # DOC/DOCX:
  #   aceito somente em XXDA e XXRE Dimensional.
  param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$FolderPath,
    [switch]$OriginalTifOnly
  )

  $folder = $FolderPath.Trim()

  if (-not $folder) {
    throw "O caminho da pesquisa local ficou vazio."
  }

  if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
    throw "A pasta de pesquisa local nao foi encontrada: '$folder'."
  }

  $entries = foreach (
    $file in Get-ChildItem `
      -LiteralPath $folder `
      -File `
      -Recurse `
      -Force `
      -ErrorAction SilentlyContinue |
      Sort-Object FullName
  ) {
    $fullName = ([string]$file.FullName).Trim()

    if (-not $fullName) {
      continue
    }

    if (Test-DcaExcludedFolderPath -Path $fullName) {
      continue
    }

    $extension = ([string]$file.Extension).Trim()
    $isPdf = $extension -ieq ".pdf"
    $isOriginalTif = (
      $OriginalTifOnly -and
      $extension -ieq ".tif" -and
      (Test-DcaPathSegment -Path $fullName -Segment "Desenhos Originais")
    )
    $isWord = $extension -in @(".doc", ".docx")
    $isExcel = $extension -in @(".xls", ".xlsx", ".xlsm")
    $isOffice = $isWord -or $isExcel

    if ($file.Name -like '~$*') { continue }

    $wordCategory =
    if ($isOffice) {
      Get-DcaWordCategoryFromPath -Path $fullName
    }
    else {
      $null
    }

    $isAllowedWord = (
      $isOffice -and
      -not [string]::IsNullOrWhiteSpace($wordCategory)
    )

    if (
      ($OriginalTifOnly -and -not $isOriginalTif) -or
      (-not $OriginalTifOnly -and -not $isPdf -and -not $isAllowedWord)
    ) {
      continue
    }

    $typeDisplayName = $null

    if ($isOriginalTif) {
      $typeDisplayName = "DCA Desenho Original - TIF"
    }
    elseif ($isOffice -and $wordCategory -ieq "XXDA") {
      $typeDisplayName = "XXDA - somente Dataset"
    }
    elseif ($isOffice -and $wordCategory -ieq "XXRE") {
      $typeDisplayName = "XXRE Dimensional - somente Dataset"
    }

    [PSCustomObject]@{
      Name = [string]$file.Name
      BaseName = ([string][System.IO.Path]::GetFileNameWithoutExtension($file.Name)).Trim()
      FullName = $fullName
      Extension = $extension
      DocumentType = if ($isOriginalTif) { "Original" } elseif ($isOffice) { "DatasetOnly" } else { $null }
      TypeDisplayName = $typeDisplayName
      IsNdt = $false
      IsWord = [bool]$isWord
      IsExcel = [bool]$isExcel
      FromVault = $false
    }
  }

  return @($entries)
}

function Confirm-DcaLocalPdf {
  # Garante o PDF localmente: se ja existe no disco/cache, retorna o caminho;
  # se veio do Vault e nao esta local, solicita uma copia ao PDM.
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Entry,
    [switch]$OriginalTifOnly
  )

  # --- 1. Validar a entrada ---
  $entryPath = ([string]$Entry.FullName).Trim()
  $documentLabel = if ($OriginalTifOnly) { "TIF" } else { "PDF/documento" }
  if (-not $entryPath) { throw "A entrada do $documentLabel nao possui um caminho completo." }
  $officeExtensions = @(".doc", ".docx", ".xls", ".xlsx", ".xlsm")
  $allowedExtensions = if ($OriginalTifOnly) { @(".tif") } else { @(".pdf") + $officeExtensions }
  $entryExtension = [System.IO.Path]::GetExtension($entryPath)

  if ($entryExtension -notin $allowedExtensions) {
    throw (
      "O arquivo informado nao possui uma extensao permitida. " +
      "Permitidas: $($allowedExtensions -join ', '). Arquivo: '$entryPath'."
    )
  }

  if (
    $OriginalTifOnly -and
    -not (Test-DcaPathSegment -Path $entryPath -Segment "Desenhos Originais")
  ) {
    throw "O arquivo TIF nao pertence a categoria Desenhos Originais: '$entryPath'."
  }

  $isWordEntry = $entryExtension -in $officeExtensions

  if ($isWordEntry) {
    $inXxdaFolder = Test-DcaPathSegment `
      -Path $entryPath `
      -Segment "XXDA"

    $inXxreFolder = Test-DcaPathSegment `
      -Path $entryPath `
      -Segment "XXRE"

    if (-not $inXxdaFolder -and -not $inXxreFolder) {
      throw (
        "Arquivo Word encontrado fora das categorias permitidas. " +
        "Somente XXDA e XXRE aceitam DOC ou DOCX: '$entryPath'."
      )
    }
  }

  # --- 2. Arquivo ja disponivel ---
  if (Test-Path -LiteralPath $entryPath -PathType Leaf) {
    $localFile = Get-Item -LiteralPath $entryPath -ErrorAction Stop
    if ($localFile.Length -le 0) { throw "O arquivo $documentLabel encontrado no disco esta vazio: '$entryPath'." }
    return $localFile.FullName
  }

  # --- 3. So o Vault pode fornecer o arquivo ---
  $vault = $script:DcaVault
  $entryFromVault = $Entry.PSObject.Properties["FromVault"] -and [bool]$Entry.FromVault
  if (-not $entryFromVault -or $null -eq $vault) { throw "$documentLabel nao encontrado no disco: '$entryPath'." }

  # --- 4. Localizar o arquivo no Vault ---
  Write-Info "Baixando o documento do vault..."

  [object]$parentFolder = $null
  $pdmFile = $vault.GetFileFromPath($entryPath, [ref]$parentFolder)
  if ($null -eq $pdmFile) { throw "Nao foi possivel obter o arquivo no vault: '$entryPath'." }
  if ($null -eq $parentFolder) { throw "Nao foi possivel obter a pasta do arquivo no vault: '$entryPath'." }

  $folderId = [int]$parentFolder.ID
  $fileVersion = 0

  Invoke-DcaDetail {
    @(
      "  Preparando download pelo PDM:"
      "    Arquivo:     '$entryPath'"
      "    Pasta ID:    '$folderId'"
      "    Versao:      '$fileVersion'"
      "    Tipo arquivo: $($pdmFile.GetType().FullName)"
      "    Tipo pasta:   $($parentFolder.GetType().FullName)"
    ) | ForEach-Object { Write-Host $_ -ForegroundColor DarkGray }
  }

  # --- 5. Solicitar a copia local (GetFileCopy da IEdmFile5, por reflexao) ---
  # O namespace do interop varia entre instalacoes; a interface e procurada pelo nome.
  # Nao usa CreateWrapperOfType: IEdmFile5 e interface COM, nao coclass.
  $typedPdmFile = $null
  try {
    $edmFile5Type = [System.AppDomain]::CurrentDomain.GetAssemblies() |
      ForEach-Object { try { $_.GetTypes() } catch { @() } } |
      Where-Object { $_.IsInterface -and $_.Name -eq "IEdmFile5" } |
      Select-Object -First 1

    # Biblioteca ainda nao carregada: tenta o caminho configurado no .env.
    if (
      $null -eq $edmFile5Type -and $env:DCA_PDM_LIB -and
      (Test-Path -LiteralPath $env:DCA_PDM_LIB -PathType Leaf)
    ) {
      $interop = [System.Reflection.Assembly]::LoadFrom($env:DCA_PDM_LIB)
      if ($null -ne $interop) {
        $edmFile5Type = $interop.GetTypes() |
          Where-Object { $_.IsInterface -and $_.Name -eq "IEdmFile5" } |
          Select-Object -First 1
      }
    }

    if ($null -eq $edmFile5Type) {
      $loadedNames = @(
        [System.AppDomain]::CurrentDomain.GetAssemblies() |
          ForEach-Object { $_.GetName().Name } | Sort-Object -Unique
      )
      throw (
        "A interface IEdmFile5 nao foi encontrada nas bibliotecas carregadas. " +
        "DCA_PDM_LIB: '$([string]$env:DCA_PDM_LIB)'. " +
        "Assemblies carregados: $($loadedNames -join ', ')"
      )
    }

    Invoke-DcaDetail {
      Write-Host "  Interface IEdmFile5 localizada:" -ForegroundColor Cyan
      Write-Host "    Nome completo: $($edmFile5Type.FullName)" -ForegroundColor DarkGray
      Write-Host "    Assembly:      $($edmFile5Type.Assembly.GetName().Name)" -ForegroundColor DarkGray
    }

    $getFileCopy = $edmFile5Type.GetMethods() |
      Where-Object { $_.Name -eq "GetFileCopy" -and $_.GetParameters().Count -eq 5 } |
      Select-Object -First 1
    if ($null -eq $getFileCopy) {
      throw "O metodo GetFileCopy com 5 parametros nao foi encontrado em '$($edmFile5Type.FullName)'."
    }

    Invoke-DcaDetail {
      Write-Host "  Assinatura de GetFileCopy:" -ForegroundColor Cyan
      $parameters = $getFileCopy.GetParameters()
      for ($i = 0; $i -lt $parameters.Count; $i++) {
        Write-Host ("    [{0}] {1} {2} | ByRef: {3}" -f
          $i, $parameters[$i].ParameterType.FullName, $parameters[$i].Name, $parameters[$i].ParameterType.IsByRef
        ) -ForegroundColor DarkGray
      }
    }

    # Posicoes 1 (versao) e 2 (pasta) sao atualizadas pelo Invoke quando ByRef.
    $arguments = [object[]]@([int]0, [int]0, [int]$folderId, [int]0, [string]"")

    $unknownPointer = [System.IntPtr]::Zero
    try {
      # Referencia tipada como IEdmFile5 a partir do objeto COM do Vault.
      $unknownPointer = [System.Runtime.InteropServices.Marshal]::GetIUnknownForObject($pdmFile)
      if ($unknownPointer -eq [System.IntPtr]::Zero) {
        throw "GetIUnknownForObject retornou um ponteiro vazio para '$entryPath'."
      }

      $typedPdmFile = [System.Runtime.InteropServices.Marshal]::GetTypedObjectForIUnknown($unknownPointer, $edmFile5Type)
      if ($null -eq $typedPdmFile) {
        throw "GetTypedObjectForIUnknown nao retornou uma referencia IEdmFile5 para '$entryPath'."
      }

      Invoke-DcaDetail {
        Write-Host "  Referencia COM tipada criada:" -ForegroundColor Cyan
        Write-Host "    Interface: '$($edmFile5Type.FullName)'" -ForegroundColor DarkGray
        Write-Host "    Tipo RCW:  '$($typedPdmFile.GetType().FullName)'" -ForegroundColor DarkGray
      }

      try {
        # Primeira tentativa: utiliza o ID numerico da pasta.
        $null = $getFileCopy.Invoke(
          $typedPdmFile,
          $arguments
        )
      }
      catch {
        $firstGetFileCopyError =
        $_.Exception.GetBaseException().Message

        Invoke-DcaDetail {
          Write-Warn (
            "GetFileCopy com FolderID falhou: " +
            "$firstGetFileCopyError"
          )

          Write-Info (
            "Tentando novamente com o caminho da pasta..."
          )
        }

        # O terceiro parametro de GetFileCopy aceita tanto o
        # FolderID quanto o caminho da pasta. Alguns arquivos do
        # PDM falham com o ID, mas funcionam com o caminho.
        $vaultFolderPath =
        [string](
          Split-Path `
            -LiteralPath $entryPath `
            -Parent
        )

        if ([string]::IsNullOrWhiteSpace($vaultFolderPath)) {
          throw (
            "Nao foi possivel determinar a pasta do Vault " +
            "para '$entryPath'. Erro original: " +
            $firstGetFileCopyError
          )
        }

        $arguments =
        [object[]]@(
          [int]0,
          [object]0,
          [object]$vaultFolderPath,
          [int]0,
          [string]""
        )

        $null = $getFileCopy.Invoke(
          $typedPdmFile,
          $arguments
        )
    } }
    finally {
      # Libera so a referencia adicional; $pdmFile ainda e usado no fluxo.
      if ($unknownPointer -ne [System.IntPtr]::Zero) {
        $null = [System.Runtime.InteropServices.Marshal]::Release($unknownPointer)
      }
    }

    $fileVersion =
    $arguments[1]

    $returnedFolder =
    $arguments[2]

    if (
      $null -ne $returnedFolder -and
      $returnedFolder -is [int]
    ) {
      $folderId =
      [int]$returnedFolder
    }

    Invoke-DcaDetail {
      Write-Host "  Solicitacao de copia enviada ao PDM." -ForegroundColor Green
      Write-Host "    Versao retornada: '$fileVersion'" -ForegroundColor DarkGray
      Write-Host "    Pasta retornada:  '$folderId'" -ForegroundColor DarkGray
    }
  }
  catch {
    $baseException = $_.Exception.GetBaseException()

    $hresultText =
    if ($null -ne $baseException) {
      "0x{0:X8}" -f (
        [System.BitConverter]::ToUInt32(
          [System.BitConverter]::GetBytes(
            [int]$baseException.HResult
          ),
          0
        )
      )
    }
    else {
      "<indisponivel>"
    }

    throw (
      "Nao foi possivel disponibilizar o documento no cache local. " +
      "Arquivo: '$entryPath'. " +
      "Extensao: '$entryExtension'. " +
      "FileVersion: '$fileVersion'. " +
      "FolderID: '$folderId'. " +
      "HRESULT: '$hresultText'. " +
      "Tipo da excecao: '$($baseException.GetType().FullName)'. " +
      "Detalhe: $($baseException.Message)"
    )
  }

  # --- 6. Obter e validar o caminho local (GetLocalPath tambem e da IEdmFile5) ---
  $getLocalPath = $edmFile5Type.GetMethods() |
    Where-Object { $_.Name -eq "GetLocalPath" -and $_.GetParameters().Count -eq 1 } |
    Select-Object -First 1
  if ($null -eq $getLocalPath) {
    throw "O metodo GetLocalPath com 1 parametro nao foi encontrado em '$($edmFile5Type.FullName)'."
  }
  if ($null -eq $typedPdmFile) { throw "A referencia COM tipada ficou NULL antes de GetLocalPath." }

  Invoke-DcaDetail {
    Write-Host "  Executando GetLocalPath por reflexao:" -ForegroundColor Cyan
    Write-Host "    Interface: '$($edmFile5Type.FullName)'" -ForegroundColor DarkGray
    Write-Host "    Pasta ID:  '$($parentFolder.ID)'" -ForegroundColor DarkGray
  }

  try {
    $localCachePath = [string]$getLocalPath.Invoke($typedPdmFile, [object[]]@([int]$parentFolder.ID))
  }
  catch {
    throw (
      "Nao foi possivel obter o caminho local do $documentLabel. Arquivo: '$entryPath'. " +
      "FolderID: '$($parentFolder.ID)'. Detalhe: $($_.Exception.GetBaseException().Message)"
    )
  }

  Invoke-DcaDetail {
    Write-Host "  Caminho retornado por GetLocalPath:" -ForegroundColor Green
    Write-Host "    '$localCachePath'" -ForegroundColor DarkGray
  }

  $localCachePath = $localCachePath.Trim()
  if (-not $localCachePath) { throw "O Vault nao retornou o caminho do cache local para '$entryPath'." }
  if (-not (Test-Path -LiteralPath $localCachePath -PathType Leaf)) {
    throw "O arquivo nao foi encontrado no cache local do PDM: '$localCachePath'."
  }
  $localCacheExtension = [System.IO.Path]::GetExtension($localCachePath)

  if ($localCacheExtension -notin $allowedExtensions) {
    throw (
      "O arquivo retornado pelo cache do PDM possui uma extensao nao permitida: " +
      "'$localCachePath'."
    )
  }

  if (
    $localCacheExtension -in $officeExtensions
  ) {
    $localInXxda = Test-DcaPathSegment `
      -Path $localCachePath `
      -Segment "XXDA"

    $localInXxre = Test-DcaPathSegment `
      -Path $localCachePath `
      -Segment "XXRE"

    # O caminho do cache normalmente preserva a estrutura do Vault.
    if (-not $localInXxda -and -not $localInXxre) {
      throw (
        "O arquivo Word retornado pelo cache nao pertence a XXDA ou XXRE: " +
        "'$localCachePath'."
      )
    }
  }

  $localCacheFile = Get-Item -LiteralPath $localCachePath -ErrorAction Stop
  if ($localCacheFile.Length -le 0) { throw "O $documentLabel disponibilizado no cache do PDM esta vazio: '$localCachePath'." }

  # --- 7. Caminho local validado ---
  return $localCacheFile.FullName
}
