function Set-DcaRecoverApprovalData {
    param(
        [Parameter(Mandatory)]$Revision,
        [string]$ItemCode,
        [string]$Approver,
        [string]$ApprovalDate
    )

    # O RecoverData espelha o cartao: campos vazios no PDM tambem sao limpos no Teamcenter.
    $approverClean = ([string]$Approver).Trim()
    $approvalDateClean = ([string]$ApprovalDate).Trim()

    $properties = @{
        "gd5AprovadorPDM" = $approverClean
        "gd5AprovadorPDMData" = ""
    }

    # Converter a data usando a biblioteca oficial SOA.
    if ($approvalDateClean -ne "") {

        $parsedDate = [datetime]::MinValue

        $validDate = [datetime]::TryParseExact(
            $approvalDateClean,
            "dd/MM/yyyy",
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None,
            [ref]$parsedDate
        )

        if (-not $validDate) {
            throw "Data invalida para '$ItemCode': '$approvalDateClean'."
        }

        $propertyType = [System.AppDomain]::CurrentDomain.GetAssemblies() |
            ForEach-Object {
                try {
                    $_.GetType("Teamcenter.Soa.Client.Model.Property", $false)
                }
                catch { $null }
            } |
            Where-Object { $null -ne $_ } |
            Select-Object -First 1

        if ($null -eq $propertyType) {
            throw "Tipo Property da biblioteca SOA nao encontrado."
        }

        $dateMethod = $propertyType.GetMethods() |
            Where-Object {
                $_.Name -eq "ToDateString" -and
                $_.GetParameters().Count -eq 1
            } |
            Where-Object {
                $_.GetParameters()[0].ParameterType -eq [datetime]
            } |
            Select-Object -First 1

        if ($null -eq $dateMethod) {
            throw "Property.ToDateString(DateTime) nao encontrado."
        }

        $convertedDate = [string]$dateMethod.Invoke(
            $null,
            @($parsedDate)
        )

        if ([string]::IsNullOrWhiteSpace($convertedDate)) {
            throw "Conversao da data retornou vazia."
        }

        $properties["gd5AprovadorPDMData"] = $convertedDate
    }

    # Localizar os tipos SOA.
    $assemblies = [System.AppDomain]::CurrentDomain.GetAssemblies()

    $propInfoType = $null
    $nameValueType = $null

    foreach ($assembly in $assemblies) {
        if ($null -eq $propInfoType) {
            $propInfoType = $assembly.GetType(
                "Teamcenter.Services.Strong.Core._2010_09.DataManagement.PropInfo",
                $false
            )
        }

        if ($null -eq $nameValueType) {
            $nameValueType = $assembly.GetType(
                "Teamcenter.Services.Strong.Core._2010_09.DataManagement.NameValueStruct1",
                $false
            )
        }
    }

    if ($null -eq $propInfoType -or $null -eq $nameValueType) {
        throw "Tipos SOA de SetProperties nao encontrados."
    }

    # Preparar as propriedades.
    $entries = [System.Array]::CreateInstance(
        $nameValueType,
        $properties.Count
    )

    $index = 0

    foreach ($name in $properties.Keys) {
        $entry = [System.Activator]::CreateInstance($nameValueType)

        $entry.Name = [string]$name
        $entry.Values = [string[]]@($properties[$name])

        $entries.SetValue($entry, $index)
        $index++
    }

    # Preparar o objeto de revisao.
    $propInfo = [System.Activator]::CreateInstance($propInfoType)

    $propInfo.Object = Get-DcaTeamcenterBaseObject $Revision
    $propInfo.VecNameVal = $entries
    $propInfo.Timestamp = [datetime]::MinValue

    $propInfoArray = [System.Array]::CreateInstance($propInfoType, 1)
    $propInfoArray.SetValue($propInfo, 0)

    # Localizar SetProperties.
    $service = Get-TeamcenterDataManagementService

    $method = $service.GetType().GetMethods() |
        Where-Object {
            $parameters = $_.GetParameters()

            $_.Name -eq "SetProperties" -and
            $parameters.Count -eq 2 -and
            $parameters[0].ParameterType -eq $propInfoArray.GetType() -and
            $parameters[1].ParameterType -eq [string[]]
        } |
        Select-Object -First 1

    if ($null -eq $method) {
        throw "SetProperties(PropInfo[], string[]) nao encontrado."
    }

    Write-Info "Atualizando aprovador e data de '$ItemCode'..."

    $arguments = [object[]]::new(2)
    $arguments[0] = $propInfoArray
    $arguments[1] = [string[]]@()

    try {
        $response = $method.Invoke($service, $arguments)
    }
    catch {
        $root = Get-DcaTeamcenterRootException $_.Exception
        throw "Falha ao atualizar '$ItemCode': $($root.Message)"
    }

    if ($null -eq $response -or $null -eq $response.Data) {
        throw "SetProperties nao retornou ServiceData para '$ItemCode'."
    }

    $errors = @(
        Get-TeamcenterServiceErrors -ServiceData $response.Data
    )

    if ($errors.Count -gt 0) {
        throw "Teamcenter rejeitou a atualizacao: $($errors -join ' | ')"
    }

    # Recarregar as propriedades para conferir os valores.
    Update-DcaTeamcenterObjectProperties `
        -ModelObject $Revision `
        -PropertyNames ([string[]]@($properties.Keys))

    foreach ($name in $properties.Keys) {
        $actualValue = Get-TeamcenterModelPropertyText `
            -ModelObject $Revision `
            -PropertyName $name

        Write-Info "$name = '$actualValue'"
    }

    Write-Success "Dados de aprovacao enviados ao Teamcenter: $ItemCode"

    return $true
}