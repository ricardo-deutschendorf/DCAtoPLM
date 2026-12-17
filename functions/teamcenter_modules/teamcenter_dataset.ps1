# ============================================================
# REVISAO DE DESTINO E IMPORTACAO DE DATASET
# ============================================================
# Recupera uma revisao existente e importa um PDF (ou o SLDDRW da
# Folha NDT) como Dataset associado a essa revisao.
#   1. recupera a revisao de um Item e diagnostica suas relacoes;
#   2. verifica se o Dataset ja existe;
#   3. valida o PDF e executa ImportarPDF;
#   4. importa o desenho NDT (ImportarOffice) e o vincula a Pasta NDT
#      do DCA Processo;
#   5. localiza Processo e Folhas NDT pelo codigo.
# Nao cria Items ou revisoes e nao inicia workflows.
# ============================================================

# Localiza a revisao do Item com getItemRevisionfromItem (Importar GD).
function Get-TeamcenterRevision {
  param([Parameter(Mandatory)][ValidateNotNull()]$Item)

  if ($null -eq $Item) { throw "O Item do Teamcenter nao foi fornecido." }
  if ($null -eq $script:TeamcenterFunctions) { throw "As funcoes do Teamcenter nao foram carregadas. Execute Connect-Teamcenter primeiro." }

  # PSObject.BaseObject recupera o objeto tecnico quando o PowerShell o encapsula.
  if ($null -ne $Item.PSObject.BaseObject) { $Item = $Item.PSObject.BaseObject }

  $getRevisionMethod = Get-TeamcenterMethod -MethodName "getItemRevisionfromItem" -ParameterCount 1

  try { $revision = $getRevisionMethod.Invoke($null, @($Item)) }
  catch {
    $root = $_.Exception; while ($null -ne $root.InnerException) { $root = $root.InnerException }
    throw "Nao foi possivel recuperar a revisao do Item: $($root.Message)"
  }

  if ($null -eq $revision) { return $null }
  if ($null -ne $revision.PSObject.BaseObject) { $revision = $revision.PSObject.BaseObject }

  return $revision
}

# Diagnostico: le as relacoes mais comuns da revisao e retorna os objetos
# secundarios encontrados. So le; nenhum Dataset e criado, alterado ou removido.
function Show-DcaTeamcenterRevisionDatasets {
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Revision,
    [string[]]$RelationNames
  )

  # --- 1. Normalizar e validar a revisao ---
  if ($null -ne $Revision.PSObject.BaseObject) { $Revision = $Revision.PSObject.BaseObject }
  if ($null -eq $Revision) { throw "A revisao nao foi fornecida para o diagnostico dos Datasets." }

  $revisionTypeName = $Revision.GetType().FullName
  if ($revisionTypeName -notmatch '(?i)(ItemRevision|Revision)$') {
    throw "O objeto recebido nao e uma revisao valida. Tipo recebido: '$revisionTypeName'."
  }

  # --- 2. Obter o DataManagementService e o metodo GetProperties ---
  $dataManagementService = Get-TeamcenterDataManagementService

  $getPropertiesMethod = $dataManagementService.GetType().GetMethods() |
    Where-Object { $_.Name -ieq "GetProperties" -and $_.GetParameters().Count -eq 2 } | Select-Object -First 1
  if ($null -eq $getPropertiesMethod) { throw "DataManagementService.GetProperties nao foi encontrado." }

  # A relacao usada pelo Importar GD varia conforme o modelo do Teamcenter:
  # testa as mais comuns sem assumir qual e a usada.
  $relationPropertyNames = [string[]]@("IMAN_specification", "IMAN_reference", "IMAN_Rendering", "IMAN_manifestation", "IMAN_requirement")
  if ($null -ne $RelationNames -and $RelationNames.Count -gt 0) { $relationPropertyNames = [string[]]$RelationNames }

  # --- 3. Carregar as propriedades da revisao ---
  $revisionArrayType = $getPropertiesMethod.GetParameters()[0].ParameterType
  if (-not $revisionArrayType.IsArray) { throw "O primeiro parametro de GetProperties nao e um array." }

  $modelObjectType = $revisionArrayType.GetElementType()
  if ($null -eq $modelObjectType) { throw "O tipo dos objetos de GetProperties nao foi identificado." }

  $loadProperties = {
    param($objectArray, $names)
    $arguments = [object[]]::new(2); $arguments[0] = $objectArray; $arguments[1] = $names
    $getPropertiesMethod.Invoke($dataManagementService, $arguments)
  }

  $revisionArray = [System.Array]::CreateInstance($modelObjectType, 1)
  $revisionArray.SetValue($Revision, 0)

  $propertyResponse = & $loadProperties $revisionArray $relationPropertyNames
  if ($null -ne $propertyResponse) {
    $propertyErrors = @(Get-TeamcenterServiceErrors -ServiceData $propertyResponse)
    if ($propertyErrors.Count -gt 0) { Write-Warn "Algumas propriedades nao puderam ser carregadas: $($propertyErrors -join ' | ')" }
  }

  # --- 4. GetProperty (a versao atual do modelo cliente nao tem GetPropertyObject) ---
  $getPropertyMethod = $Revision.GetType().GetMethods() |
    Where-Object { $_.Name -eq "GetProperty" -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType -eq [string] } |
    Select-Object -First 1
  if ($null -eq $getPropertyMethod) { throw "O metodo GetProperty(string) nao foi encontrado no objeto de revisao '$revisionTypeName'." }

  # --- 5. Ler os objetos de cada relacao ---
  Invoke-DcaDetail {
    Write-AnimatedLine ""
    Write-Host "  Diagnostico das relacoes da revisao:" -ForegroundColor Cyan
    Write-Host "  Tipo da revisao: $revisionTypeName" -ForegroundColor DarkGray
    Write-Host ""
  }

  $foundObjects = [System.Collections.Generic.List[object]]::new()

  foreach ($relationName in $relationPropertyNames) {
    Invoke-DcaDetail { Write-Host "  Relacao: $relationName" -ForegroundColor White }

    try {
      $propertyObject = $getPropertyMethod.Invoke($Revision, @([string]$relationName))

      if ($null -eq $propertyObject) {
        Invoke-DcaDetail { Write-Host "    Propriedade nao disponivel." -ForegroundColor DarkGray }
        continue
      }

      # A colecao pode vir de uma propriedade publica ou de um getter, conforme a versao das bibliotecas SOA.
      $arrayValueProperty = $propertyObject.GetType().GetProperties() |
        Where-Object { $_.Name -match "(?i)^(ModelObjectArrayValue|ObjectArrayValue)$" } | Select-Object -First 1

      $relatedObjects = @()

      if ($null -ne $arrayValueProperty) { $relatedObjects = @($arrayValueProperty.GetValue($propertyObject, $null)) }
      else {
        $arrayValueMethod = $propertyObject.GetType().GetMethods() |
          Where-Object { $_.Name -match "(?i)^(get_|Get)(ModelObjectArrayValue|ObjectArrayValue)$" -and $_.GetParameters().Count -eq 0 } |
          Select-Object -First 1

        if ($null -ne $arrayValueMethod) { $relatedObjects = @($arrayValueMethod.Invoke($propertyObject, @())) }
        else {
          Invoke-DcaDetail {
            Write-Host "    O tipo da propriedade nao disponibiliza um array de objetos relacionados." -ForegroundColor DarkGray
            Write-Host "    Tipo da propriedade: $($propertyObject.GetType().FullName)" -ForegroundColor DarkGray
          }
        }
      }

      $relatedObjects = @($relatedObjects | Where-Object { $null -ne $_ })

      if ($relatedObjects.Count -eq 0) {
        Invoke-DcaDetail { Write-Host "    Nenhum objeto relacionado." -ForegroundColor DarkGray }
        continue
      }
      Invoke-DcaDetail { Write-Host "    Objetos encontrados: $($relatedObjects.Count)" -ForegroundColor Green }

      # Carrega as propriedades que identificam os objetos relacionados e comparam os Datasets.
      try {
        $relatedObjectArray = [System.Array]::CreateInstance($modelObjectType, $relatedObjects.Count)
        for ($i = 0; $i -lt $relatedObjects.Count; $i++) {
          if ($null -ne $relatedObjects[$i].PSObject.BaseObject) { $relatedObjects[$i] = $relatedObjects[$i].PSObject.BaseObject }
          $relatedObjectArray.SetValue($relatedObjects[$i], $i)
        }

        $relatedPropertyResponse = & $loadProperties $relatedObjectArray ([string[]]@("object_name", "object_string", "object_type"))

        if ($null -ne $relatedPropertyResponse) {
          $relatedPropertyErrors = @(Get-TeamcenterServiceErrors -ServiceData $relatedPropertyResponse)
          if ($relatedPropertyErrors.Count -gt 0 -and $Details) {
            Write-Warn "Algumas propriedades dos objetos relacionados nao foram carregadas: $($relatedPropertyErrors -join ' | ')"
          }
        }
      }
      catch {
        Invoke-DcaDetail {
          $root = $_.Exception; while ($null -ne $root.InnerException) { $root = $root.InnerException }
          Write-Warn "Nao foi possivel carregar todas as propriedades dos objetos relacionados: $($root.Message)"
        }
      }

      foreach ($related in $relatedObjects) {
        if ($null -ne $related.PSObject.BaseObject) { $related = $related.PSObject.BaseObject }

        $relatedTypeName = $related.GetType().FullName
        $relatedName = Get-TeamcenterModelPropertyText -ModelObject $related -PropertyName "object_name"
        $relatedId = Get-TeamcenterModelPropertyText -ModelObject $related -PropertyName "object_string"
        $relatedBusinessType = Get-TeamcenterModelPropertyText -ModelObject $related -PropertyName "object_type"

        Invoke-DcaDetail {
          Write-Host "    Tipo tecnico: $relatedTypeName" -ForegroundColor Gray
          if (-not [string]::IsNullOrWhiteSpace([string]$relatedBusinessType)) { Write-Host "    Tipo Teamcenter: '$relatedBusinessType'" -ForegroundColor Gray }
          Write-Host "    Nome: '$relatedName'" -ForegroundColor Gray
          if (-not [string]::IsNullOrWhiteSpace([string]$relatedId)) { Write-Host "    Identificacao: '$relatedId'" -ForegroundColor DarkGray }
          Write-Host ""
        }

        $foundObjects.Add([PSCustomObject]@{
            Relation = $relationName
            TypeName = $relatedTypeName
            BusinessType = [string]$relatedBusinessType
            ObjectName = [string]$relatedName
            ObjectString = [string]$relatedId
            Object = $related
        })
      }
    }
    catch {
      $root = $_.Exception; while ($null -ne $root.InnerException) { $root = $root.InnerException }
      Invoke-DcaDetail { Write-Host "    Nao foi possivel ler: $($root.Message)" -ForegroundColor DarkGray }
    }
  }

  return $foundObjects.ToArray()
}

# Verifica se a revisao ja possui um Dataset com o nome esperado antes de
# ImportarPDF. So consulta; nada e criado ou alterado.
function Test-DcaTeamcenterDatasetExists {
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Revision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetName,
    [string]$DatasetRevision
  )

  $datasetNameClean = $DatasetName.Trim()
  $datasetRevisionClean = ([string]$DatasetRevision).Trim().ToUpperInvariant()

  if ($datasetNameClean -eq "") { throw "O nome esperado do Dataset ficou vazio." }

  # So objetos de Dataset (pelo tipo tecnico ou pelo tipo Teamcenter).
  $datasetCandidates = @(
    Show-DcaTeamcenterRevisionDatasets -Revision $Revision |
      Where-Object { [string]$_.TypeName -match '(?i)(Dataset|PDF)' -or [string]$_.BusinessType -match '(?i)(Dataset|PDF)' }
  )

  Invoke-DcaDetail { Write-Host "  Datasets encontrados na revisao: $($datasetCandidates.Count)" -ForegroundColor DarkGray }

  # A comparacao usa o nome e o object_string; DatasetRevision so e registrada no retorno.
  foreach ($candidate in $datasetCandidates) {
    $foundName = ([string]$candidate.ObjectName).Trim()
    $foundString = ([string]$candidate.ObjectString).Trim()

    Invoke-DcaDetail {
      Write-Host "  Comparando Dataset:" -ForegroundColor DarkGray
      Write-Host "    Esperado: '$datasetNameClean'" -ForegroundColor DarkGray
      Write-Host "    Encontrado: '$foundName'" -ForegroundColor DarkGray
      Write-Host "    Relacao: '$($candidate.Relation)'" -ForegroundColor DarkGray
    }

    $nameMatches = $foundName -ieq $datasetNameClean -or $foundString -ieq $datasetNameClean -or
    $foundString -like "$datasetNameClean/*" -or $foundString -like "$datasetNameClean *"
    if (-not $nameMatches) { continue }

    return [PSCustomObject]@{
      Exists = $true
      DatasetName = $foundName
      DatasetRevision = $datasetRevisionClean
      Relation = [string]$candidate.Relation
      TypeName = [string]$candidate.TypeName
      ObjectString = $foundString
      Dataset = $candidate.Object
      ErrorMessage = $null
    }
  }

  return [PSCustomObject]@{
    Exists = $false
    DatasetName = $datasetNameClean
    DatasetRevision = $datasetRevisionClean
    Relation = $null
    TypeName = $null
    ObjectString = $null
    Dataset = $null
    ErrorMessage = $null
  }
}

# Verifica se a revisao ja possui um Dataset de um tipo especifico.
function Test-DcaTeamcenterDatasetTypeExists {
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Revision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetType
  )

  $datasetTypeClean = $DatasetType.Trim()
  $dataset = @(
    Show-DcaTeamcenterRevisionDatasets -Revision $Revision |
      Where-Object { [string]$_.BusinessType -ieq $datasetTypeClean } |
      Select-Object -First 1
  )

  if ($dataset.Count -gt 0) {
    return [PSCustomObject]@{
      Exists = $true
      Dataset = $dataset[0].Object
      DatasetName = [string]$dataset[0].ObjectName
      Relation = [string]$dataset[0].Relation
      TypeName = [string]$dataset[0].TypeName
    }
  }

  return [PSCustomObject]@{
    Exists = $false
    Dataset = $null
    DatasetName = ""
    Relation = ""
    TypeName = ""
  }
}

# Valida os dados e chama ImportarPDF (Importar GD) para associar o PDF a revisao.
function Import-TeamcenterPdf {
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Revision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ItemCode,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetRevision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$FilePath
  )

  # --- 1. Validar a revisao e o arquivo PDF ---
  Invoke-DcaDetail {
    Write-Host "  Diagnostico inicial de Import-TeamcenterPdf:" -ForegroundColor Cyan
    Write-Host "    ItemCode: '$ItemCode'" -ForegroundColor DarkGray
    Write-Host "    DatasetName: '$DatasetName'" -ForegroundColor DarkGray
    Write-Host "    DatasetRevision: '$DatasetRevision'" -ForegroundColor DarkGray
    Write-Host "    FilePath: '$FilePath'" -ForegroundColor DarkGray
    Write-Host "    Tipo de FilePath: $($FilePath.GetType().FullName)" -ForegroundColor DarkGray
    Write-Host "    Comprimento de FilePath: $($FilePath.Length)" -ForegroundColor DarkGray
  }

  if ($null -eq $Revision) { throw "A revisao do Item '$ItemCode' nao foi fornecida." }
  if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { throw "PDF nao encontrado em '$FilePath'." }

  $pdfFile = Get-Item -LiteralPath $FilePath -ErrorAction Stop
  if ($pdfFile.Extension -ine ".pdf") { throw "O arquivo informado nao possui extensao PDF: '$FilePath'." }
  if ($pdfFile.Length -le 0) { throw "O PDF informado para '$ItemCode' esta vazio." }

  $FilePath = $pdfFile.FullName

  if ($FilePath.IndexOfAny([System.IO.Path]::GetInvalidPathChars()) -ge 0) {
    $pathCharacterCodes = @($FilePath.ToCharArray() | ForEach-Object { [int][char]$_ }) -join ", "
    throw "O caminho do PDF possui caracteres invalidos. Caminho: '$FilePath'. Codigos dos caracteres: $pathCharacterCodes"
  }

  # --- 2. Normalizar a revisao e validar o tipo (aceita revisoes especializadas) ---
  if ($null -ne $Revision.PSObject.BaseObject) { $Revision = $Revision.PSObject.BaseObject }

  $revisionTypeName = $Revision.GetType().FullName
  if ($revisionTypeName -notmatch '(?i)(ItemRevision|Revision)$') {
    throw "A revisao recebida nao e um objeto de revisao valido. Tipo recebido: '$revisionTypeName'."
  }

  # --- 3. Normalizar os dados do Dataset ---
  $datasetId = $DatasetName.Trim()
  $datasetRevisionClean = $DatasetRevision.Trim().ToUpperInvariant()

  if ($datasetId -eq "") { throw "O nome do Dataset ficou vazio para '$ItemCode'." }
  if ($datasetRevisionClean -eq "") { throw "A revisao do Dataset ficou vazia para '$ItemCode'." }

  # --- 4. Localizar ImportarPDF: (1) id do Dataset, (2) revisao, (3) caminho do PDF,
  #        (4) objeto de revisao, (5) indicador booleano exigido pelo importador ---
  $importMethod = Get-TeamcenterMethod -MethodName "ImportarPDF" -ParameterCount 5

  Invoke-DcaDetail {
    Write-Host "  Assinatura selecionada de ImportarPDF:" -ForegroundColor Cyan
    $importParameters = $importMethod.GetParameters()
    for ($i = 0; $i -lt $importParameters.Count; $i++) {
      Write-Host ("    [{0}] {1} {2}" -f $i, $importParameters[$i].ParameterType.FullName, $importParameters[$i].Name) -ForegroundColor DarkGray
    }
    Write-Host "    Retorno: $($importMethod.ReturnType.FullName)" -ForegroundColor DarkGray
  }

  $invokeArguments = [object[]]::new(5)
  $invokeArguments[0] = [string]$datasetId
  $invokeArguments[1] = [string]$datasetRevisionClean
  $invokeArguments[2] = [string]$FilePath
  $invokeArguments[3] = $Revision
  $invokeArguments[4] = [bool]$false

  Invoke-DcaDetail {
    Write-Host "  Dados enviados ao ImportarPDF:" -ForegroundColor Cyan
    Write-Host "    Dataset ID:       '$datasetId'" -ForegroundColor Gray
    Write-Host "    Dataset Revision: '$datasetRevisionClean'" -ForegroundColor Gray
    Write-Host "    Arquivo:          '$FilePath'" -ForegroundColor Gray
    Write-Host "    Tipo da revisao:  '$revisionTypeName'" -ForegroundColor Gray
  }

  # --- 5. Importar (pode criar o Dataset de verdade; as validacoes locais ja terminaram) ---
  try { $importResult = $importMethod.Invoke($null, $invokeArguments) }
  catch {
    $root = $_.Exception; while ($null -ne $root.InnerException) { $root = $root.InnerException }
    throw "Falha ao importar o PDF para '$ItemCode': $($root.Message)"
  }

  $importResultText = ([string]$importResult).Trim()

  if ($importResultText -eq "") { throw "ImportarPDF nao retornou uma confirmacao para '$ItemCode'." }
  if ($importResultText -notmatch '^(?i:sim|true|1|yes)$') {
    throw "ImportarPDF nao confirmou a importacao de '$ItemCode'. Retorno recebido: '$importResultText'."
  }

  return $importResultText
}

# Confirma se o Dataset possui um arquivo ligado à named reference do PDF.
function Test-DcaTeamcenterDatasetHasPdfReference {
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Dataset
  )

  $Dataset = Get-DcaTeamcenterBaseObject $Dataset
  Update-DcaTeamcenterObjectProperties `
    -ModelObject $Dataset `
    -PropertyNames @("ref_list", "ref_names")

  $referenceNames = @($Dataset.Ref_names)
  $referenceFiles = @($Dataset.Ref_list)
  $referenceCount = [Math]::Min($referenceNames.Count, $referenceFiles.Count)

  for ($index = 0; $index -lt $referenceCount; $index++) {
    $referenceName = ([string]$referenceNames[$index]).Trim()
    $referenceFileUid = ([string]$referenceFiles[$index].Uid).Trim()
    if (
      $referenceName -ieq "PDF_Reference" -and
      -not [string]::IsNullOrWhiteSpace($referenceFileUid)
    ) {
      return $true
    }
  }

  return $false
}

function Send-DcaPdfToDataset {
  param($Connection, $Dataset, [string]$FilePath)

  if (-not ("DcaUpload" -as [type])) {
    $folder = Split-Path $env:DCA_IMPORTER_PATH
    $refs = @(Get-ChildItem $folder -Filter "TcSoa*.dll" | ForEach-Object { $_.FullName })

    Add-Type -ReferencedAssemblies $refs -TypeDefinition @"
using Teamcenter.Soa.Client;
using Teamcenter.Soa.Client.Model;
using Teamcenter.Services.Loose.Core._2006_03.FileManagement;

public static class DcaUpload {
  public static object Enviar(Connection connection, ModelObject dataset, string path) {
    var info = new DatasetFileInfo();
    info.AllowReplace = true;
    info.ClientId = "ImportarPrt";
    info.FileName = path;
    info.IsText = false;
    info.NamedReferencedName = "PDF_Reference";

    var input = new GetDatasetWriteTicketsInputData();
    input.CreateNewVersion = true;
    input.Dataset = dataset;
    input.DatasetFileInfos = new DatasetFileInfo[] { info };

    var utility = new FileManagementUtility(connection);
    return utility.PutFiles(new GetDatasetWriteTicketsInputData[] { input });
  }
}
"@
  }

  return [DcaUpload]::Enviar($Connection, $Dataset, $FilePath)
}

# Cria e anexa um segundo Dataset PDF sem passar pela rotina ImportarPDF,
# que substitui ou rejeita o Dataset PDF já associado à revisão.
function Import-TeamcenterPdfAsAdditionalDataset {
  param(
    [Parameter(Mandatory)][ValidateNotNull()]$Revision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetRevision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$FilePath,
    [AllowNull()]$ExistingDataset
  )

  $revisionObject = Get-DcaTeamcenterBaseObject $Revision
  if ($revisionObject.GetType().FullName -notmatch '(?i)(ItemRevision|Revision)$') {
    throw "A revisao recebida nao e valida para o Dataset adicional."
  }

  $file = Get-Item -LiteralPath $FilePath -ErrorAction Stop
  if ($file.Extension -ine ".pdf" -or $file.Length -le 0) {
    throw "O arquivo do Dataset adicional nao e um PDF valido: '$FilePath'."
  }

  $datasetId = $DatasetName.Trim()
  $datasetRevisionClean = $DatasetRevision.Trim().ToUpperInvariant()
  if ([string]::IsNullOrWhiteSpace($datasetId)) {
    throw "O ID do Dataset adicional ficou vazio."
  }
  if ([string]::IsNullOrWhiteSpace($datasetRevisionClean)) {
    throw "A revisao do Dataset adicional ficou vazia."
  }

  Write-Info "Criando um Dataset PDF adicional sem substituir os existentes..."

  $connection = Get-TeamcenterConnection

  $fileManagementServiceType = [System.AppDomain]::CurrentDomain.GetAssemblies() |
    ForEach-Object {
    try {
      $_.GetType("Teamcenter.Services.Strong.Core.FileManagementService", $false, $false)
    }
    catch {
      $null
    }
  } |
    Where-Object { $null -ne $_ } |
    Select-Object -First 1
  if ($null -eq $fileManagementServiceType) {
    throw "O tipo FileManagementService nao foi encontrado."
  }

  $getFileManagementService = $fileManagementServiceType.GetMethods() |
    Where-Object {
    $parameters = $_.GetParameters()
    $_.Name -ieq "getService" -and
    $_.IsStatic -and
    $parameters.Count -eq 1 -and
    $parameters[0].ParameterType.IsAssignableFrom($connection.GetType())
  } |
    Select-Object -First 1
  if ($null -eq $getFileManagementService) {
    throw "FileManagementService.getService nao foi encontrado."
  }

  $fileManagementUtilityType = [System.AppDomain]::CurrentDomain.GetAssemblies() |
    ForEach-Object {
    try {
      $_.GetType("Teamcenter.Soa.Client.FileManagementUtility", $false, $false)
    }
    catch {
      $null
    }
  } |
    Where-Object { $null -ne $_ } |
    Select-Object -First 1
  if ($null -eq $fileManagementUtilityType) {
    throw "O tipo FileManagementUtility nao foi encontrado."
  }

  $fileManagementUtilityConstructor = $fileManagementUtilityType.GetConstructors() |
    Where-Object {
    $parameters = $_.GetParameters()
    $parameters.Count -eq 1 -and
    $parameters[0].ParameterType.IsAssignableFrom($connection.GetType())
  } |
    Select-Object -First 1
  if ($null -eq $fileManagementUtilityConstructor) {
    throw "FileManagementUtility nao possui um construtor compativel com a conexao."
  }

  $fileManagementUtility = $fileManagementUtilityConstructor.Invoke(@($connection))
  if ($null -eq $fileManagementUtility) {
    throw "FileManagementUtility retornou NULL."
  }

  $fileManagementService = $getFileManagementService.Invoke($null, @($connection))
  if ($null -eq $fileManagementService) {
    throw "FileManagementService retornou NULL."
  }

  $dataManagementServiceType = [System.AppDomain]::CurrentDomain.GetAssemblies() |
    ForEach-Object {
    try {
      $_.GetType("Teamcenter.Services.Strong.Core.DataManagementService", $false, $false)
    }
    catch {
      $null
    }
  } |
    Where-Object { $null -ne $_ } |
    Select-Object -First 1
  if ($null -eq $dataManagementServiceType) {
    throw "O tipo DataManagementService nao foi encontrado."
  }

  $getDataManagementService = $dataManagementServiceType.GetMethods() |
    Where-Object {
    $parameters = $_.GetParameters()
    $_.Name -ieq "getService" -and
    $_.IsStatic -and
    $parameters.Count -eq 1 -and
    $parameters[0].ParameterType.IsAssignableFrom($connection.GetType())
  } |
    Select-Object -First 1
  if ($null -eq $getDataManagementService) {
    throw "DataManagementService.getService nao foi encontrado."
  }

  $dataService = $getDataManagementService.Invoke($null, @($connection))
  if ($null -eq $dataService) {
    throw "DataManagementService retornou NULL."
  }

  if ($null -ne $ExistingDataset) {
    $dataset = Get-DcaTeamcenterBaseObject $ExistingDataset
    if (Test-DcaTeamcenterDatasetHasPdfReference -Dataset $dataset) {
      throw "O Dataset '$datasetId' ja possui PDF_Reference; a referencia existente nao sera substituida."
    }
  }
  else {
    $createDatasetsMethod = $dataService.GetType().GetMethods() |
      Where-Object {
      if ($_.Name -ine "CreateDatasets2" -or $_.GetParameters().Count -ne 1) {
        return $false
      }
      $inputArrayType = $_.GetParameters()[0].ParameterType
      $inputArrayType.IsArray -and
      $inputArrayType.GetElementType().Name -ieq "DatasetProperties2"
    } |
      Select-Object -First 1
    if ($null -eq $createDatasetsMethod) {
      throw "DataManagementService.CreateDatasets2 nao foi encontrado."
    }

    $datasetInputType = $createDatasetsMethod.GetParameters()[0].ParameterType.GetElementType()
    $datasetInput = [System.Activator]::CreateInstance($datasetInputType)
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "ClientId" -Value "ImportarPdf"
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "Type" -Value "PDF"
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "Name" -Value $datasetId
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "Description" -Value "PDF Importado"
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "ToolUsed" -Value "PDF_Tool"
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "DatasetId" -Value $datasetId
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "DatasetRev" -Value $datasetRevisionClean
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "Container" -Value $revisionObject
    Set-DcaObjectMemberValue -InputObject $datasetInput -MemberName "RelationType" -Value "IMAN_specification"

    $datasetInputArray = [System.Array]::CreateInstance($datasetInputType, 1)
    $datasetInputArray.SetValue($datasetInput, 0)

    try {
      $createResponse = $createDatasetsMethod.Invoke(
        $dataService,
        [object[]]@(,$datasetInputArray)
      )
    }
    catch {
      $rootException = Get-DcaTeamcenterRootException $_.Exception
      throw "Falha ao criar o Dataset PDF adicional '$datasetId': $($rootException.Message)"
    }

    if ($null -eq $createResponse) {
      throw "CreateDatasets2 retornou NULL para '$datasetId'."
    }

    $serviceData = $createResponse.ServData
    if ($null -eq $serviceData) { $serviceData = $createResponse.ServiceData }
    if ($null -eq $serviceData) { Write-Warn "CreateDatasets2 nao retornou ServiceData." }

    $createErrors = @(if ($null -ne $serviceData) { Get-TeamcenterServiceErrors -ServiceData $serviceData })
    if ($createErrors.Count -gt 0) {
      throw "O Teamcenter rejeitou a criacao do Dataset '$datasetId': $($createErrors -join ' | ')"
    }

    if ($null -eq $createResponse.Output -or $createResponse.Output.Count -ne 1) {
      throw "CreateDatasets2 nao retornou exatamente um Dataset para '$datasetId'."
    }

    $dataset = Get-DcaTeamcenterBaseObject $createResponse.Output[0].Dataset
    if ($null -eq $dataset) {
      throw "CreateDatasets2 nao retornou o objeto Dataset '$datasetId'."
    }
  }

  $datasetUid = ([string]$dataset.Uid).Trim()
  Write-Info "UID do Dataset: '$datasetUid'"
  if ([string]::IsNullOrWhiteSpace($datasetUid) -or $datasetUid -eq "AAAAAAAAAAAAAA") {
    throw "O Dataset '$datasetId' nao foi criado no Teamcenter (UID nulo)."
  }

  Update-DcaTeamcenterObjectProperties `
    -ModelObject $dataset `
    -PropertyNames @("object_name", "ref_names", "ref_list")

  $response = Send-DcaPdfToDataset -Connection $connection -Dataset $dataset -FilePath $file.FullName
  $putErrors = @(Get-TeamcenterServiceErrors -ServiceData $response)
  if ($putErrors.Count -gt 0) { throw "Teamcenter rejeitou o PDF: $($putErrors -join ' | ')" }

  return "Sim"
}

# Importa o SLDDRW como Dataset (tipo, ferramenta e referencia vindos do .env)
# na revisao da folha NDT, usando ImportarOffice.
function Import-DcaNdtDrawing {
  param(
    [Parameter(Mandatory)]$Revision,
    [Parameter(Mandatory)][string]$DatasetName,
    [Parameter(Mandatory)][string]$DatasetRevision,
    [Parameter(Mandatory)]$DrawingEntry,
    [Parameter(Mandatory)][string]$TemporaryFolder
  )

  # --- 1. Configuracao obrigatoria do .env ---
  $datasetType = ([string]$env:DCA_TC_NDT_DRAWING_DATASET_TYPE).Trim()
  $toolUsed = ([string]$env:DCA_TC_NDT_DRAWING_TOOL).Trim()
  $reference = ([string]$env:DCA_TC_NDT_DRAWING_REFERENCE).Trim()

  foreach ($pair in @(
      @("DCA_TC_NDT_DRAWING_DATASET_TYPE", $datasetType),
      @("DCA_TC_NDT_DRAWING_TOOL", $toolUsed),
      @("DCA_TC_NDT_DRAWING_REFERENCE", $reference)
  )) {
    if ([string]::IsNullOrWhiteSpace([string]$pair[1])) { throw "$($pair[0]) nao esta configurado no .env." }
  }

  # --- 2. Comparar o cache local com a versao mais recente do Vault ---
  $drawingSourcePath = ([string]$DrawingEntry.FullName).Trim()
  $drawingPath = $null
  $localDrawingExists = Test-Path -LiteralPath $drawingSourcePath -PathType Leaf
  $localDrawingHash = $null

  if ($localDrawingExists) {
    $localDrawingHash = (Get-FileHash -LiteralPath $drawingSourcePath -Algorithm SHA256 -ErrorAction Stop).Hash
  }

  $vault = Get-DcaVault

  if ($null -ne $vault) {
    Write-Info "Consultando a versao mais recente do desenho NDT no Vault..."
    $parentFolder = $null
    $pdmFile = $vault.GetFileFromPath($drawingSourcePath, [ref]$parentFolder)

    if ($null -eq $pdmFile) { throw "O desenho NDT nao foi encontrado no Vault: '$drawingSourcePath'." }
    if ($null -eq $parentFolder) { throw "A pasta do desenho NDT nao foi encontrada no Vault." }

    $folderId = [int]$parentFolder.ID
    $fileVersion = 0
    $edmFile5Type = [System.AppDomain]::CurrentDomain.GetAssemblies() |
      ForEach-Object { try { $_.GetTypes() } catch { @() } } |
      Where-Object { $_.IsInterface -and $_.Name -eq "IEdmFile5" } |
      Select-Object -First 1

    if ($null -eq $edmFile5Type) {
      throw "A interface IEdmFile5 nao foi encontrada nas bibliotecas carregadas."
    }

    $getFileCopy = $edmFile5Type.GetMethods() |
      Where-Object { $_.Name -eq "GetFileCopy" -and $_.GetParameters().Count -eq 5 } |
      Select-Object -First 1
    $getLocalPath = $edmFile5Type.GetMethods() |
      Where-Object { $_.Name -eq "GetLocalPath" -and $_.GetParameters().Count -eq 1 } |
      Select-Object -First 1
    if ($null -eq $getFileCopy) {
      throw "O metodo GetFileCopy com 5 parametros nao foi encontrado em '$($edmFile5Type.FullName)'."
    }
    if ($null -eq $getLocalPath) {
      throw "O metodo GetLocalPath com 1 parametro nao foi encontrado em '$($edmFile5Type.FullName)'."
    }

    $unknownPointer = [System.IntPtr]::Zero
    try {
      $unknownPointer = [System.Runtime.InteropServices.Marshal]::GetIUnknownForObject($pdmFile)
      $typedPdmFile = [System.Runtime.InteropServices.Marshal]::GetTypedObjectForIUnknown(
        $unknownPointer,
        $edmFile5Type
      )

      # Versao 0 solicita a mais recente; Invoke despacha pela interface COM tipada.
      $copyArguments = [object[]]@([int]0, [int]0, [int]$folderId, [int]0, [string]"")
      $null = $getFileCopy.Invoke($typedPdmFile, $copyArguments)
      $fileVersion = $copyArguments[1]

      $drawingPath = [string]$getLocalPath.Invoke(
        $typedPdmFile,
        [object[]]@([int]$parentFolder.ID)
      )
    }
    catch {
      throw (
        "Falha ao obter a versao mais recente do desenho NDT no Vault: " +
        $_.Exception.GetBaseException().Message
      )
    }
    finally {
      if ($unknownPointer -ne [System.IntPtr]::Zero) {
        $null = [System.Runtime.InteropServices.Marshal]::Release($unknownPointer)
      }
    }

    if ([string]::IsNullOrWhiteSpace($drawingPath) -or -not (Test-Path -LiteralPath $drawingPath -PathType Leaf)) {
      throw "O desenho NDT nao ficou disponivel no cache apos consulta ao Vault: '$drawingPath'."
    }

    $vaultDrawingHash = (Get-FileHash -LiteralPath $drawingPath -Algorithm SHA256 -ErrorAction Stop).Hash

    Invoke-DcaDetail {
      Write-Host "  Conferencia do desenho SLDDRW:" -ForegroundColor Cyan
      Write-Host ("    Cache local antes da consulta: {0}" -f $(if ($localDrawingExists) { "encontrado" } else { "nao encontrado" })) -ForegroundColor DarkGray
      Write-Host "    Versao retornada pelo Vault:   '$fileVersion'" -ForegroundColor DarkGray
      if ($localDrawingHash) {
        Write-Host "    SHA256 antes da consulta:       '$localDrawingHash'" -ForegroundColor DarkGray
        Write-Host "    SHA256 da versao do Vault:      '$vaultDrawingHash'" -ForegroundColor DarkGray
        if ($localDrawingHash -eq $vaultDrawingHash) {
          Write-Host "    Comparacao: conteudo identico; o cache ja correspondia a versao do Vault." -ForegroundColor Green
        }
        else {
          Write-Host "    Comparacao: conteudo diferente; a versao do Vault foi disponibilizada e sera usada." -ForegroundColor Yellow
        }
      }
      else {
        Write-Host "    SHA256 da versao do Vault:      '$vaultDrawingHash'" -ForegroundColor DarkGray
        Write-Host "    Comparacao: sem copia local anterior; a versao do Vault sera usada." -ForegroundColor Green
      }
      Write-Host "    Arquivo usado:                  '$drawingPath'" -ForegroundColor DarkGray
    }
  }
  elseif ($localDrawingExists) {
    $drawingPath = $drawingSourcePath
    Invoke-DcaDetail {
      Write-Warn "O Vault nao esta disponivel; usando o SLDDRW do cache local sem comparacao com a versao mais recente."
      Write-Host "    Arquivo usado: '$drawingPath'" -ForegroundColor DarkGray
      Write-Host "    SHA256 local:   '$localDrawingHash'" -ForegroundColor DarkGray
    }
  }
  else {
    throw "Nao foi possivel obter a conexao com o Vault e o desenho NDT nao existe no cache local: '$drawingSourcePath'."
  }

  if ([string]::IsNullOrWhiteSpace($drawingPath) -or -not (Test-Path -LiteralPath $drawingPath -PathType Leaf)) {
    throw "O desenho NDT nao ficou disponivel localmente: '$drawingSourcePath'."
  }

  # --- 3. Copia local com nome simples (sem espaco nem colchetes) ---
  $temporaryDrawingPath = Join-Path -Path $TemporaryFolder -ChildPath ($DatasetName + [System.IO.Path]::GetExtension($drawingPath))
  Copy-Item -LiteralPath $drawingPath -Destination $temporaryDrawingPath -Force

  $temporaryDrawingFile = Get-Item -LiteralPath $temporaryDrawingPath -ErrorAction Stop
  if ($temporaryDrawingFile.Length -le 0) { throw "A copia local do desenho NDT esta vazia: '$temporaryDrawingPath'." }

  # --- 4. Localizar ImportarGD.Controller.Functions.ImportarOffice (7 parametros) ---
  $functionsType = [System.AppDomain]::CurrentDomain.GetAssemblies() |
    ForEach-Object { try { $_.GetTypes() } catch { @() } } |
    Where-Object { $_.FullName -eq "ImportarGD.Controller.Functions" } | Select-Object -First 1
  if ($null -eq $functionsType) { throw "O tipo ImportarGD.Controller.Functions nao foi encontrado." }

  $importMethod = $functionsType.GetMethods([System.Reflection.BindingFlags]::Public -bor [System.Reflection.BindingFlags]::Static) |
    Where-Object { $_.Name -eq "ImportarOffice" -and $_.GetParameters().Count -eq 7 } | Select-Object -First 1
  if ($null -eq $importMethod) { throw "A sobrecarga ImportarOffice com 7 parametros nao foi encontrada." }

  $revisionObject = $Revision.PSObject.BaseObject
  if ($null -eq $revisionObject) { $revisionObject = $Revision }

  Write-Info "Importando o desenho NDT..."

  Invoke-DcaDetail {
    Write-Host "  Dados enviados ao ImportarOffice:" -ForegroundColor Cyan
    Write-Host "    Dataset ID:       '$DatasetName'" -ForegroundColor DarkGray
    Write-Host "    Dataset Revision: '$DatasetRevision'" -ForegroundColor DarkGray
    Write-Host "    Arquivo:          '$temporaryDrawingPath'" -ForegroundColor DarkGray
    Write-Host "    Dataset Type:     '$datasetType'" -ForegroundColor DarkGray
    Write-Host "    ToolUsed:         '$toolUsed'" -ForegroundColor DarkGray
    Write-Host "    Reference:        '$reference'" -ForegroundColor DarkGray
  }

  # --- 5. Executar (cada argumento convertido e atribuido por posicao, sem wrappers PSObject) ---
  $invokeArguments = [object[]]::new(7)
  $invokeArguments[0] = [string]$DatasetName
  $invokeArguments[1] = [string]$DatasetRevision
  $invokeArguments[2] = [string]$temporaryDrawingFile.FullName
  $invokeArguments[3] = $revisionObject
  $invokeArguments[4] = [string]$datasetType
  $invokeArguments[5] = [string]$toolUsed
  $invokeArguments[6] = [string]$reference

  try { $importResult = $importMethod.Invoke($null, $invokeArguments) }
  catch {
    $root = $_.Exception; while ($null -ne $root.InnerException) { $root = $root.InnerException }
    throw "Falha no ImportarOffice para '$DatasetName': $($root.Message)"
  }

  # O ImportarOffice pode exibir erro em janela e retornar normalmente:
  # confirma que um Dataset diferente do PDF foi anexado a revisao.
  $drawingDatasets = @(
    Show-DcaTeamcenterRevisionDatasets -Revision $revisionObject |
      Where-Object { [string]$_.BusinessType -notmatch '(?i)^PDF$' -and [string]$_.TypeName -notmatch '(?i)\.PDF$' }
  )
  if ($drawingDatasets.Count -eq 0) { throw "O ImportarOffice nao anexou um Dataset de desenho para '$DatasetName'." }

  $importResultText = ([string]$importResult).Trim()
  Invoke-DcaDetail { Write-Host "  Retorno do ImportarOffice: '$importResultText'" }

  # Sucesso real: "Sim" + espacos + "Dataset criado no Teamcenter".
  if ($importResultText -notmatch '(?i)^sim\b') { throw "O ImportarOffice nao criou o Dataset de '$DatasetName'. Retorno: '$importResultText'." }

  return $importResultText
}

# ============================================================
# VINCULO DO DESENHO NDT A PASTA NDT DO DCA PROCESSO
# ============================================================

function Get-DcaModelObjectUid {
  param($ModelObject)

  if ($null -eq $ModelObject) { return "" }

  try { return ([string]$ModelObject.Uid).Trim() }
  catch { return "" }
}

# Carrega propriedades de um objeto e devolve os erros do servico.
function Update-DcaModelObjectProperties {
  param(
    [Parameter(Mandatory)]$ModelObject,
    [Parameter(Mandatory)][string[]]$PropertyNames
  )

  if ($null -ne $ModelObject.PSObject.BaseObject) { $ModelObject = $ModelObject.PSObject.BaseObject }

  $dataManagementService = Get-TeamcenterDataManagementService

  $getPropertiesMethod = $dataManagementService.GetType().GetMethods() |
    Where-Object { $_.Name -ieq "GetProperties" -and $_.GetParameters().Count -eq 2 } | Select-Object -First 1
  if ($null -eq $getPropertiesMethod) { throw "DataManagementService.GetProperties nao foi encontrado." }

  $objectType = $getPropertiesMethod.GetParameters()[0].ParameterType.GetElementType()
  $objectArray = [System.Array]::CreateInstance($objectType, 1)
  $objectArray.SetValue($ModelObject, 0)

  $arguments = [object[]]::new(2)
  $arguments[0] = $objectArray
  $arguments[1] = [string[]]$PropertyNames

  $response = $getPropertiesMethod.Invoke($dataManagementService, $arguments)
  if ($null -eq $response) { return @() }

  return @(Get-TeamcenterServiceErrors -ServiceData $response)
}

# Cria uma relacao (GRM) entre dois objetos com DataManagementService.CreateRelations.
function New-DcaTeamcenterRelation {
  param(
    [Parameter(Mandatory)]$PrimaryObject,
    [Parameter(Mandatory)]$SecondaryObject,
    [Parameter(Mandatory)][string]$RelationType
  )

  if ($null -ne $PrimaryObject.PSObject.BaseObject) { $PrimaryObject = $PrimaryObject.PSObject.BaseObject }
  if ($null -ne $SecondaryObject.PSObject.BaseObject) { $SecondaryObject = $SecondaryObject.PSObject.BaseObject }

  $dataManagementService = Get-TeamcenterDataManagementService

  $createRelationsMethod = $dataManagementService.GetType().GetMethods() | Where-Object {
    if ($_.Name -ine "CreateRelations" -or $_.GetParameters().Count -ne 1) { return $false }
    $parameterType = $_.GetParameters()[0].ParameterType
    $parameterType.IsArray -and $parameterType.GetElementType().Name -ieq "Relationship"
  } | Select-Object -First 1
  if ($null -eq $createRelationsMethod) { throw "DataManagementService.CreateRelations nao foi encontrado." }

  $relationshipType = $createRelationsMethod.GetParameters()[0].ParameterType.GetElementType()
  $relationship = [System.Activator]::CreateInstance($relationshipType)

  $memberValues = [ordered]@{
    PrimaryObject = $PrimaryObject
    SecondaryObject = $SecondaryObject
    RelationType = [string]$RelationType
    ClientId = [string]"DcaNdtPasta"
  }

  $memberFlags = [System.Reflection.BindingFlags]::Public -bor [System.Reflection.BindingFlags]::Instance -bor [System.Reflection.BindingFlags]::IgnoreCase
  $memberTypes = [System.Reflection.MemberTypes]::Property -bor [System.Reflection.MemberTypes]::Field

  foreach ($memberName in $memberValues.Keys) {
    $member = $relationshipType.GetMember($memberName, $memberTypes, $memberFlags) | Select-Object -First 1
    if ($null -eq $member) { throw "O membro '$memberName' nao foi encontrado em '$($relationshipType.FullName)'." }

    if ($member -is [System.Reflection.PropertyInfo]) { $member.SetValue($relationship, $memberValues[$memberName], $null) }
    else { $member.SetValue($relationship, $memberValues[$memberName]) }
  }

  $relationshipArray = [System.Array]::CreateInstance($relationshipType, 1)
  $relationshipArray.SetValue($relationship, 0)

  $arguments = [object[]]::new(1)
  $arguments[0] = $relationshipArray

  try { $response = $createRelationsMethod.Invoke($dataManagementService, $arguments) }
  catch {
    $root = $_.Exception; while ($null -ne $root.InnerException) { $root = $root.InnerException }
    throw "Falha ao criar a relacao '$RelationType': $($root.Message)"
  }

  # A resposta pode ser o proprio ServiceData ou conter um.
  $serviceData = $response
  if ($null -ne $response) {
    $serviceDataProperty = $response.GetType().GetProperty("ServiceData")
    if ($null -ne $serviceDataProperty) {
      $nestedServiceData = $serviceDataProperty.GetValue($response, $null)
      if ($null -ne $nestedServiceData) { $serviceData = $nestedServiceData }
    }
  }

  if ($null -ne $serviceData) {
    $serviceErrors = @(Get-TeamcenterServiceErrors -ServiceData $serviceData)
    if ($serviceErrors.Count -gt 0) { throw "O Teamcenter recusou a relacao '$RelationType': $($serviceErrors -join ' | ')" }
  }
}

# Depois de importar o SLDDRW na Folha NDT, procura o DCA Processo de mesmo codigo
# e relaciona o Dataset do desenho a Pasta NDT dele (relacao GD5PastaNDT).
# Nao lanca excecao: problemas viram aviso.
function Add-DcaNdtDrawingToProcessFolder {
  param(
    [Parameter(Mandatory)]$NdtRevision,
    [Parameter(Mandatory)][string]$ProcessItemCode,
    [string]$RelationName = "GD5PastaNDT"
  )

  $processCode = $ProcessItemCode.Trim()

  try {
    $ndtRevisionObject = $NdtRevision.PSObject.BaseObject
    if ($null -eq $ndtRevisionObject) { $ndtRevisionObject = $NdtRevision }

    # --- 1. Dataset do desenho na revisao da Folha NDT ---
    $datasetType = ([string]$env:DCA_TC_NDT_DRAWING_DATASET_TYPE).Trim()

    $drawingDataset = @(
      Show-DcaTeamcenterRevisionDatasets -Revision $ndtRevisionObject | Where-Object { [string]$_.BusinessType -ieq $datasetType }
    ) | Select-Object -First 1

    if ($null -eq $drawingDataset) { throw "O Dataset '$datasetType' nao foi encontrado na revisao da Folha NDT." }

    # --- 2. DCA Processo de mesmo codigo, escolhido pelo tipo do Item ---
    Invoke-DcaDetail { Write-Host "  Procurando o DCA Processo '$processCode' para vincular o desenho NDT..." -ForegroundColor Cyan }

    $processMatch = Find-DcaProcessRevisionByCode -ItemCode $processCode

    if ($null -eq $processMatch -or $null -eq $processMatch.Revision) {
      Invoke-DcaDetail { Write-Host "  Sem DCA Processo para '$processCode'." -ForegroundColor DarkGray }
      return [PSCustomObject]@{ Status = "ProcessoNaoEncontrado" }
    }

    $processRevision = $processMatch.Revision.PSObject.BaseObject
    if ($null -eq $processRevision) { $processRevision = $processMatch.Revision }

    # --- 3. ID da revisao do Processo (para as mensagens) ---
    $null = @(Update-DcaModelObjectProperties -ModelObject $processRevision -PropertyNames @("item_revision_id"))
    $processRevisionId = ([string](Get-TeamcenterModelPropertyText -ModelObject $processRevision -PropertyName "item_revision_id")).Trim()

    # --- 4. O desenho ja esta na pasta? (compara por UID; sem UID, pelo object_string) ---
    $drawingUid = Get-DcaModelObjectUid $drawingDataset.Object

    $matchesDrawing = {
      param($RelatedEntry)
      $relatedUid = Get-DcaModelObjectUid $RelatedEntry.Object
      if ($drawingUid -and $relatedUid) { return ($relatedUid -eq $drawingUid) }
      return ([string]$RelatedEntry.ObjectString -ieq [string]$drawingDataset.ObjectString)
    }

    $existingObjects = @(Show-DcaTeamcenterRevisionDatasets -Revision $processRevision -RelationNames @($RelationName))

    if (@($existingObjects | Where-Object { & $matchesDrawing $_ }).Count -gt 0) {
      Invoke-DcaDetail { Write-Host "  O desenho NDT ja esta vinculado a Pasta NDT do Processo '$processCode/$processRevisionId'." -ForegroundColor DarkGray }
      return [PSCustomObject]@{ Status = "JaVinculado"; Target = "$processCode/$processRevisionId" }
    }

    # --- 5. Criar a relacao Processo -> Dataset do desenho ---
    New-DcaTeamcenterRelation -PrimaryObject $processRevision -SecondaryObject $drawingDataset.Object -RelationType $RelationName

    # --- 6. Confirmar ---
    $objectsAfter = @(Show-DcaTeamcenterRevisionDatasets -Revision $processRevision -RelationNames @($RelationName))

    if (@($objectsAfter | Where-Object { & $matchesDrawing $_ }).Count -gt 0) {
      Invoke-DcaDetail { Write-Host "  O desenho NDT foi vinculado a Pasta NDT do Processo '$processCode/$processRevisionId'." -ForegroundColor DarkGray }
      return [PSCustomObject]@{ Status = "Vinculado"; Target = "$processCode/$processRevisionId" }
    }

    Write-Warn "A relacao com a Pasta NDT foi solicitada, mas nao foi possivel confirma-la. Confira no Teamcenter."
    return [PSCustomObject]@{ Status = "NaoConfirmado" }
  }
  catch {
    $root = $_.Exception; while ($null -ne $root.InnerException) { $root = $root.InnerException }

    Write-Warn "O desenho NDT foi importado, mas nao foi vinculado a Pasta NDT do Processo '$processCode': $($root.Message)"

    return [PSCustomObject]@{ Status = "Erro"; ErrorMessage = [string]$root.Message }
  }
}

# Localiza o DCA Processo pelo codigo, sem perguntar ao usuario. Usa a saved query e
# fica so com o Item do tipo configurado em *_PROCESS_ITEM_TYPE no .env; itens de
# outro tipo com o mesmo codigo (por exemplo Design) sao ignorados.
function Find-DcaProcessRevisionByCode {
  param([Parameter(Mandatory)][string]$ItemCode)

  $sourceCodeClean = $ItemCode.Trim().ToUpperInvariant()
  $cacheKey = $sourceCodeClean -replace '(?i)-FP$', ''

  # 0. Processo criado nesta execucao.
  if ($null -ne $script:DcaCreatedProcessRevisions -and
    $script:DcaCreatedProcessRevisions.ContainsKey($cacheKey)) {
    Invoke-DcaDetail { Write-Host "  Processo '$cacheKey' reaproveitado da criacao desta execucao." -ForegroundColor DarkGray }
    return $script:DcaCreatedProcessRevisions[$cacheKey]
  }

  $codeClean = Get-DcaTeamcenterItemCode `
    -ItemCode $sourceCodeClean `
    -DocumentType "Processo"

  $envPrefix = if ($script:TeamcenterEnvironment -eq "Processo") { "DCA_TC_PROCESS_PROCESS" } else { "DCA_TC_TEST_PROCESS" }

  $configuredType = ([string][System.Environment]::GetEnvironmentVariable("${envPrefix}_ITEM_TYPE")).Trim()
  if ($configuredType -eq "") { $configuredType = "GD5_DCA_PROCESSO" }

  # object_type devolve o nome de exibicao ("DCA PROCESSO") e o .env tem o nome
  # interno (GD5_DCA_PROCESSO): os dois sao normalizados.
  $normalizeType = { param($TypeText) ([string]$TypeText).Trim().ToUpperInvariant() -replace '^GD5_', '' -replace '_', ' ' }
  $expectedType = & $normalizeType $configuredType

  # Valida o tipo do Item e recupera a revisao; devolve $null quando nao e Processo.
  $tryItem = {
    param($CandidateItem)

    if ($null -eq $CandidateItem) { return $null }
    if ($null -ne $CandidateItem.PSObject.BaseObject) { $CandidateItem = $CandidateItem.PSObject.BaseObject }

    $null = @(Update-DcaModelObjectProperties -ModelObject $CandidateItem -PropertyNames @("object_type"))
    $candidateType = & $normalizeType (Get-TeamcenterModelPropertyText -ModelObject $CandidateItem -PropertyName "object_type")

    Invoke-DcaDetail { Write-Host "  Candidato a Processo: tipo '$candidateType' (esperado '$expectedType')." -ForegroundColor DarkGray }
    if ($candidateType -ne $expectedType) { return $null }

    $candidateRevision = Get-TeamcenterRevision -Item $CandidateItem
    if ($null -eq $candidateRevision) { return $null }

    return [PSCustomObject]@{ Item = $CandidateItem; Revision = $candidateRevision; ItemType = $candidateType }
  }

  # 1. Saved query (pode devolver Items de outro tipo com o mesmo codigo).
  try {
    foreach ($candidate in @(Find-DcaTeamcenterItemBySavedQuery -ItemCode $codeClean)) {
      $found = & $tryItem $candidate.Item
      if ($null -ne $found) { return $found }
    }
  }
  catch {
    Invoke-DcaDetail { Write-Warn "A saved query falhou para '$codeClean': $($_.Exception.Message)" }
  }

  # 2. getItem(codigo, empresa): a empresa (gd5client) separa o Processo de um
  #    Design com o mesmo codigo.
  $getItem = Get-TeamcenterMethod -MethodName "getItem" -ParameterCount 2

  $companies = @(
    ([string][System.Environment]::GetEnvironmentVariable("${envPrefix}_CLIENT_VALUE")).Trim()
    ([string]$env:DCA_TC_DATASET_COMPANY).Trim()
  ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique

  foreach ($company in $companies) {
    Invoke-DcaDetail { Write-Host "  Tentando getItem para '$codeClean', empresa '$company'..." -ForegroundColor DarkGray }

    try { $companyItem = $getItem.Invoke($null, @([string]$codeClean, [string]$company)) }
    catch { continue }

    $found = & $tryItem $companyItem
    if ($null -ne $found) { return $found }
  }

  return $null
}

# Localiza todas as Folhas NDT do codigo informado; itens de outros tipos com o
# mesmo codigo sao ignorados.
function Find-DcaNdtRevisionsByCode {
  param([Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ItemCode)

  $ndtItemCode = $ItemCode.Trim().ToUpperInvariant() + "-NDT"

  $envPrefix = if ($script:TeamcenterEnvironment -eq "Processo") { "DCA_TC_PROCESS_NDT" } else { "DCA_TC_TEST_NDT" }

  $configuredType = ([string][System.Environment]::GetEnvironmentVariable("${envPrefix}_ITEM_TYPE")).Trim()
  if ($configuredType -eq "") { $configuredType = "GD5_DCA_NDT" }

  # object_type pode devolver o nome de exibicao e o .env o nome interno do tipo.
  $normalizeType = { param($TypeText) ([string]$TypeText).Trim().ToUpperInvariant() -replace '^GD5_', '' -replace '_', ' ' }
  $expectedType = & $normalizeType $configuredType

  $candidates = @(Find-DcaTeamcenterItemBySavedQuery -ItemCode $ndtItemCode)

  $results = [System.Collections.Generic.List[object]]::new()

  # A Saved Query pode devolver mais de uma entrada para o mesmo Item.
  $knownItemUids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

  foreach ($candidate in $candidates) {
    if ($null -eq $candidate -or $null -eq $candidate.Item) { continue }

    $candidateItem = $candidate.Item
    if ($null -ne $candidateItem.PSObject.BaseObject) { $candidateItem = $candidateItem.PSObject.BaseObject }

    $null = @(Update-DcaModelObjectProperties -ModelObject $candidateItem -PropertyNames @("object_type"))

    $candidateType = & $normalizeType (Get-TeamcenterModelPropertyText -ModelObject $candidateItem -PropertyName "object_type")

    Invoke-DcaDetail { Write-Host "  Candidato NDT '$($candidate.ObjectUid)': tipo '$candidateType' (esperado '$expectedType')." -ForegroundColor DarkGray }

    if ($candidateType -ne $expectedType) { continue }

    $candidateRevision = Get-TeamcenterRevision -Item $candidateItem
    if ($null -eq $candidateRevision) { continue }
    if ($null -ne $candidateRevision.PSObject.BaseObject) { $candidateRevision = $candidateRevision.PSObject.BaseObject }

    $itemUid = Get-DcaModelObjectUid -ModelObject $candidateItem
    if (-not [string]::IsNullOrWhiteSpace($itemUid) -and -not $knownItemUids.Add($itemUid)) { continue }

    $results.Add([PSCustomObject]@{ Item = $candidateItem; Revision = $candidateRevision; ItemType = $candidateType; ItemUid = $itemUid })
  }

  return $results.ToArray()
}

function Show-DcaNdtImportLocation {
  param([Parameter(Mandatory)]$Location)

  Write-Host ""
  Write-Host ("  Onde a folha NDT {0} foi importada:" -f $Location.SourceCode) -ForegroundColor Green
  Write-Host ("  " + ("-" * 68)) -ForegroundColor DarkGray

  Write-Host ("    Ambiente:  Teamcenter de {0}" -f $Location.Environment) -ForegroundColor White
  Write-Host ("    Item:      {0}   (tipo {1})" -f $Location.ItemCode, $Location.ItemType) -ForegroundColor White
  Write-Host ("    Revisao:   {0}   (tipo {1})" -f $Location.RevisionId, $Location.RevisionType) -ForegroundColor White

  Write-Host ""
  Write-Host "    Conteudo da revisao no Teamcenter:" -ForegroundColor Cyan

  foreach ($entry in @($Location.Contents)) {
    $kind = if ([string]$entry.BusinessType -match '(?i)^PDF$') { "PDF    " } else { "Desenho" }
    Write-Host ("      [{0}] {1}   tipo: {2}   relacao: {3}" -f $kind, $entry.ObjectName, $entry.BusinessType, $entry.Relation) -ForegroundColor Gray
  }

  Write-Host ""
  Write-Host "    Origem dos arquivos (PDM):" -ForegroundColor Cyan
  Write-Host ("      PDF:     {0}" -f $Location.PdfSource) -ForegroundColor DarkGray
  Write-Host ("      Desenho: {0}" -f $Location.DrawingSource) -ForegroundColor DarkGray

  if (-not [string]::IsNullOrWhiteSpace([string]$Location.Workflow)) {
    Write-Host ""
    Write-Host ("    Workflow:  {0}" -f $Location.Workflow) -ForegroundColor Cyan
  }
}# Copia o Word para a pasta temporaria com nome simples (codigo + extensao).
function Copy-DcaWordToTemporaryFolder {
  param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SourceWordPath,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$ItemCode
  )

  $sourcePath = $SourceWordPath.Trim()
  if (-not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) { throw "Arquivo Word de origem nao encontrado: '$sourcePath'." }

  $sourceFile = Get-Item -LiteralPath $sourcePath -ErrorAction Stop
  if ($sourceFile.Extension -notin @(".doc", ".docx", ".xls", ".xlsx", ".xlsm")) { throw "O arquivo de origem nao e Word nem Excel: '$sourcePath'." }
  if ($sourceFile.Length -le 0) { throw "O arquivo Word de origem esta vazio." }

  $temporaryFolder = ([string]$env:DCA_TEMP_FOLDER).Trim()
  if ([string]::IsNullOrWhiteSpace($temporaryFolder)) { throw "DCA_TEMP_FOLDER deve ser configurado no arquivo .env." }
  if (-not [string]::IsNullOrWhiteSpace([string]$script:DcaRunTemporaryFolder)) {
    $temporaryFolder = [string]$script:DcaRunTemporaryFolder
  }
  $null = New-Item -Path $temporaryFolder -ItemType Directory -Force -ErrorAction Stop

  $safeItemCode = ($ItemCode.Trim() -replace '[\\/:*?"<>|]', '_').Trim().TrimEnd(".", " ")
  if ([string]::IsNullOrWhiteSpace($safeItemCode)) { throw "O codigo do Item ficou vazio depois da normalizacao do nome do arquivo." }

  $temporaryFullPath = [System.IO.Path]::GetFullPath(
    (Join-Path $temporaryFolder ($safeItemCode + $sourceFile.Extension.ToLowerInvariant()))
  )

  try {
    Remove-Item -LiteralPath $temporaryFullPath -Force -ErrorAction SilentlyContinue
    Copy-Item -LiteralPath $sourceFile.FullName -Destination $temporaryFullPath -Force -ErrorAction Stop
  }
  catch {
    throw "Nao foi possivel copiar o Word para a pasta temporaria: $($_.Exception.Message)"
  }

  $temporaryFile = Get-Item -LiteralPath $temporaryFullPath -ErrorAction SilentlyContinue
  if ($null -eq $temporaryFile) { throw "O Word nao foi criado na pasta temporaria." }
  if ($temporaryFile.Length -ne $sourceFile.Length) { throw "O tamanho da copia temporaria e diferente do original." }

  return [string]$temporaryFile.FullName
}
# Importa um desenho original TIF como Dataset type "tif" na revisao.
function Import-DcaOriginalTif {
  param(
    [Parameter(Mandatory)]$Revision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetRevision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$FilePath
  )

  $tifFile = Get-Item -LiteralPath $FilePath -ErrorAction Stop
  if ($tifFile.Extension -ine ".tif" -or $tifFile.Length -le 0) {
    throw "O arquivo do Desenho Original nao e um TIF valido: '$FilePath'."
  }

  $datasetType = "TIF"
  $toolUsed = ([string]$env:DCA_TC_ORIGINAL_TIF_TOOL).Trim()
  $reference = ([string]$env:DCA_TC_ORIGINAL_TIF_REFERENCE).Trim()
  if ([string]::IsNullOrWhiteSpace($toolUsed)) {
    throw "DCA_TC_ORIGINAL_TIF_TOOL nao esta configurado no .env."
  }
  if ([string]::IsNullOrWhiteSpace($reference)) {
    throw "DCA_TC_ORIGINAL_TIF_REFERENCE nao esta configurado no .env."
  }

  $functionsType = [System.AppDomain]::CurrentDomain.GetAssemblies() |
    ForEach-Object {
      try { $_.GetType("ImportarGD.Controller.Functions", $false, $false) }
      catch { $null }
    } |
    Where-Object { $null -ne $_ } |
    Select-Object -First 1
  if ($null -eq $functionsType) {
    throw "O tipo ImportarGD.Controller.Functions nao foi encontrado."
  }

  $bindingFlags = [System.Reflection.BindingFlags]::Public -bor [System.Reflection.BindingFlags]::Static
  $importMethod = $null
  foreach ($method in $functionsType.GetMethods($bindingFlags)) {
    if ($method.Name -eq "ImportarOffice" -and $method.GetParameters().Count -eq 7) {
      $importMethod = $method
      break
    }
  }
  if ($null -eq $importMethod) {
    throw "A sobrecarga ImportarOffice com 7 parametros nao foi encontrada."
  }

  $revisionObject = $Revision.PSObject.BaseObject
  if ($null -eq $revisionObject) { $revisionObject = $Revision }

  Invoke-DcaDetail {
    Write-Info "Importando o TIF no Teamcenter..."
    Write-Host "  Dataset Type: '$datasetType'" -ForegroundColor DarkGray
    Write-Host "  ToolUsed:     '$toolUsed'" -ForegroundColor DarkGray
    Write-Host "  Reference:    '$reference'" -ForegroundColor DarkGray
  }

  $invokeArguments = [object[]]::new(7)
  $invokeArguments[0] = [string]$DatasetName
  $invokeArguments[1] = [string]$DatasetRevision
  $invokeArguments[2] = [string]$tifFile.FullName
  $invokeArguments[3] = $revisionObject
  $invokeArguments[4] = $datasetType
  $invokeArguments[5] = $toolUsed
  $invokeArguments[6] = $reference

  try {
    $importResult = $importMethod.Invoke($null, $invokeArguments)
  }
  catch {
    $rootException = Get-DcaTeamcenterRootException $_.Exception
    throw "Falha ao importar o TIF '$DatasetName': $($rootException.Message)"
  }

  $importResultText = ([string]$importResult).Trim()
  if ($importResultText -notmatch '(?i)^sim\b') {
    throw (
      "O ImportarOffice falhou ao criar o Dataset type 'tif' " +
      "para '$DatasetName'. Retorno: '$importResultText'."
    )
  }

  $tifDatasets = @(
    Show-DcaTeamcenterRevisionDatasets -Revision $revisionObject |
      Where-Object { [string]$_.BusinessType -ieq $datasetType }
  )
  if ($tifDatasets.Count -eq 0) {
    throw "O ImportarOffice informou sucesso, mas nao anexou o Dataset type 'tif' a '$DatasetName'."
  }

  return $importResultText
}

# Importa Word/Excel como Dataset na revisao, usando ImportarOffice.
# Tipo, ferramenta e referencia vem do .env, por extensao.
function Import-DcaWordDocument {
  param(
    [Parameter(Mandatory)]$Revision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DatasetRevision,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$FilePath
  )

  if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
    throw "Arquivo Word nao encontrado em '$FilePath'."
  }

  $wordFile = Get-Item -LiteralPath $FilePath -ErrorAction Stop
  $extension = ([string]$wordFile.Extension).ToLowerInvariant()
  $validExtensions = @(".doc", ".docx", ".xls", ".xlsx", ".xlsm")
  if ($extension -notin $validExtensions) {
    throw "O arquivo nao e Word nem Excel: '$FilePath'."
  }
  if ($wordFile.Length -le 0) {
    throw "O arquivo Word esta vazio: '$FilePath'."
  }

  $isExcel = $extension -in @(".xls", ".xlsx", ".xlsm")
  $envGroup = if ($isExcel) { "EXCEL" } else { "WORD" }
  $officeKind = if ($isExcel) { "Excel" } else { "Word" }
  $suffix = $extension.TrimStart(".").ToUpperInvariant()

  $datasetTypeName = "DCA_TC_${envGroup}_${suffix}_DATASET_TYPE"
  $toolUsedName = "DCA_TC_${envGroup}_${suffix}_TOOL"
  $referenceName = "DCA_TC_${envGroup}_${suffix}_REFERENCE"

  $datasetType = ([string][System.Environment]::GetEnvironmentVariable($datasetTypeName)).Trim()
  $toolUsed = ([string][System.Environment]::GetEnvironmentVariable($toolUsedName)).Trim()
  $reference = ([string][System.Environment]::GetEnvironmentVariable($referenceName)).Trim()

  if ([string]::IsNullOrWhiteSpace($datasetType)) {
    throw "$datasetTypeName nao esta configurado no .env."
  }
  if ([string]::IsNullOrWhiteSpace($toolUsed)) {
    throw "$toolUsedName nao esta configurado no .env."
  }
  if ([string]::IsNullOrWhiteSpace($reference)) {
    throw "$referenceName nao esta configurado no .env."
  }

  $functionsType = $null
  foreach ($assembly in [System.AppDomain]::CurrentDomain.GetAssemblies()) {
    try {
      $candidateType = $assembly.GetType("ImportarGD.Controller.Functions", $false)
      if ($null -ne $candidateType) {
        $functionsType = $candidateType
        break
      }
    }
    catch {
      continue
    }
  }
  if ($null -eq $functionsType) {
    throw "O tipo ImportarGD.Controller.Functions nao foi encontrado."
  }

  $bindingFlags = [System.Reflection.BindingFlags]::Public -bor [System.Reflection.BindingFlags]::Static
  $importMethod = $null
  foreach ($method in $functionsType.GetMethods($bindingFlags)) {
    if ($method.Name -eq "ImportarOffice" -and $method.GetParameters().Count -eq 7) {
      $importMethod = $method
      break
    }
  }
  if ($null -eq $importMethod) {
    throw "A sobrecarga ImportarOffice com 7 parametros nao foi encontrada."
  }

  $revisionObject = $Revision.PSObject.BaseObject
  if ($null -eq $revisionObject) {
    $revisionObject = $Revision
  }

  Write-Info "Importando o documento $officeKind..."

  Invoke-DcaDetail {
    Write-Host ("  Dados enviados ao ImportarOffice ({0}:" -f $officeKind) -ForegroundColor Cyan
    Write-Host ("    Dataset ID:       '{0}'" -f $DatasetName) -ForegroundColor DarkGray
    Write-Host ("    Dataset Revision: '{0}'" -f $DatasetRevision) -ForegroundColor DarkGray
    Write-Host ("    Arquivo:          '{0}'" -f $wordFile.FullName) -ForegroundColor DarkGray
    Write-Host ("    Dataset Type:     '{0}'" -f $datasetType) -ForegroundColor DarkGray
    Write-Host ("    ToolUsed:         '{0}'" -f $toolUsed) -ForegroundColor DarkGray
    Write-Host ("    Reference:        '{0}'" -f $reference) -ForegroundColor DarkGray
  }

  $invokeArguments = [object[]]::new(7)
  $invokeArguments[0] = [string]$DatasetName
  $invokeArguments[1] = [string]$DatasetRevision
  $invokeArguments[2] = [string]$wordFile.FullName
  $invokeArguments[3] = $revisionObject
  $invokeArguments[4] = [string]$datasetType
  $invokeArguments[5] = [string]$toolUsed
  $invokeArguments[6] = [string]$reference

  try {
    $importResult = $importMethod.Invoke($null, $invokeArguments)
  }
  catch {
    $rootException = Get-DcaTeamcenterRootException $_.Exception
    throw "Falha no ImportarOffice para '$DatasetName': $($rootException.Message)"
  }

  $importResultText = ([string]$importResult).Trim()
  Invoke-DcaDetail {
    Write-Host "  Retorno do ImportarOffice: '$importResultText'"
  }

  if ($importResultText -notmatch '(?i)^sim\b') {
    throw (
      "O ImportarOffice falhou ao criar o Dataset '$DatasetName' " +
      "para '$($wordFile.Name)'. Tipo: '$datasetType'. " +
      "Ferramenta: '$toolUsed'. Referencia: '$reference'. " +
      "Retorno: '$importResultText'."
    )
  }

  $officeDatasets = @(Show-DcaTeamcenterRevisionDatasets -Revision $revisionObject)
  $matchingDatasets = @($officeDatasets | Where-Object {
    ([string]$_.BusinessType -ieq $datasetType) -or
    ([string]$_.TypeName -ieq $datasetType)
  })
  if ($matchingDatasets.Count -eq 0) {
    throw "O ImportarOffice informou sucesso, mas nao anexou um Dataset $officeKind para '$DatasetName'."
  }

  return $importResultText
}
