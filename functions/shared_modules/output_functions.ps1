# ============================================================
# SAIDA E INTERFACE DO CONSOLE
# ============================================================
# Centraliza atrasos, cabecalhos e mensagens padronizadas.
# Tambem grava no log da execucao tudo o que vai ao console e
# os blocos de detalhe (Invoke-DcaDetail), mesmo sem -Details.
# Nao pesquisa documentos nem acessa PDM ou Teamcenter.
# ============================================================

if ($null -eq (Get-Variable -Name "OutputDelayMilliseconds" -ErrorAction SilentlyContinue)) {
    $OutputDelayMilliseconds = 0
}

if ($null -eq (Get-Variable -Name "SearchResultDelayMilliseconds" -Scope Script -ErrorAction SilentlyContinue)) {
    $script:SearchResultDelayMilliseconds = 0
}

# Estado do log e dos blocos de detalhe.
$script:DcaLogEncoding = New-Object System.Text.UTF8Encoding($true)
$script:DcaLogPendingText = ""
$script:DcaLogLastWasBlank = $false
$script:DcaInDetail = $false
$script:DcaDetailHidden = $false

# ------------------------------------------------------------
# LOG
# ------------------------------------------------------------

# Grava uma linha (ou varias) no arquivo de log. Nunca interrompe
# a execucao: uma falha de gravacao e ignorada.
function Write-DcaLogLine {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message,

        [ValidateSet("INFO", "AVISO", "ERRO", "DET")]
        [string]$Level = "INFO"
    )

    $path = [string]$script:DcaLogFilePath
    if ([string]::IsNullOrWhiteSpace($path) -or $script:DcaTranscriptStarted -ne $true) {
        return
    }

    try {
        if ([string]::IsNullOrWhiteSpace($Message)) {
            if ($script:DcaLogLastWasBlank) { return }
            $script:DcaLogLastWasBlank = $true
            [System.IO.File]::AppendAllText($path, [Environment]::NewLine, $script:DcaLogEncoding)
            return
        }

        $script:DcaLogLastWasBlank = $false
        $stamp = (Get-Date).ToString("HH:mm:ss.fff")
        $tag = "[$Level]"
        $text = (
            ($Message -split "\r?\n") |
                ForEach-Object { "$stamp $tag $_" }
        ) -join [Environment]::NewLine

        [System.IO.File]::AppendAllText(
            $path,
            $text + [Environment]::NewLine,
            $script:DcaLogEncoding
        )
    }
    catch {
    }
}

# Substitui o cmdlet Write-Host dentro desta execucao: registra a
# linha no log e depois exibe no console normalmente.
function Write-Host {
    param(
        [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
        [AllowNull()][AllowEmptyString()][AllowEmptyCollection()]
        [object[]]$Object,

        [switch]$NoNewline,
        [object]$Separator,
        [System.ConsoleColor]$ForegroundColor,
        [System.ConsoleColor]$BackgroundColor
    )

    $separatorText = if ($PSBoundParameters.ContainsKey("Separator")) { [string]$Separator } else { " " }
    $text = (@($Object) | ForEach-Object { [string]$_ }) -join $separatorText

    if ($NoNewline) {
        $script:DcaLogPendingText += $text
    }
    else {
        $fullText = $script:DcaLogPendingText + $text
        $script:DcaLogPendingText = ""

        $level = if ($fullText -match '^\s*Algo deu errado:') { "ERRO" }
        elseif ($fullText -match '^\s*Atencao:') { "AVISO" }
        elseif ($script:DcaInDetail) { "DET" }
        elseif ($PSBoundParameters.ContainsKey("ForegroundColor") -and
            $ForegroundColor -eq [System.ConsoleColor]::Red) { "ERRO" }
        else { "INFO" }

        Write-DcaLogLine -Message $fullText -Level $level
    }

    Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters
}

# Registra no log a pergunta e a resposta digitada. Respostas
# seguras (senha) nunca sao gravadas.
function Read-Host {
    param(
        [Parameter(Position = 0)]
        [string]$Prompt,

        [switch]$AsSecureString
    )

    $answer = Microsoft.PowerShell.Utility\Read-Host @PSBoundParameters

    if ($AsSecureString) {
        Write-DcaLogLine -Message "$Prompt <oculto>"
    }
    else {
        Write-DcaLogLine -Message "$Prompt $([string]$answer)"
    }

    return $answer
}

# ------------------------------------------------------------
# DETALHES
# ------------------------------------------------------------

# Executa um bloco de detalhe sempre. Com -Details, o console
# mostra a saida. Sem -Details, a saida do console e suprimida,
# mas continua indo para o log.
function Invoke-DcaDetail {
    param(
        [Parameter(Mandatory, Position = 0)]
        [scriptblock]$Block
    )

    $previousInDetail = $script:DcaInDetail
    $previousHidden = $script:DcaDetailHidden
    $script:DcaInDetail = $true

    try {
        if ($Details) {
            & $Block
        }
        else {
            $script:DcaDetailHidden = $true
            & $Block 6>$null
        }
    }
    finally {
        $script:DcaInDetail = $previousInDetail
        $script:DcaDetailHidden = $previousHidden
    }
}

# Linha de detalhe isolada: console somente com -Details, log sempre.
function Write-DcaDetail {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message,

        [System.ConsoleColor]$Color = [System.ConsoleColor]::DarkGray
    )

    Invoke-DcaDetail { Write-Host $Message -ForegroundColor $Color }
}

# ------------------------------------------------------------
# CONSOLE
# ------------------------------------------------------------

# Escreve uma linha com cor e atraso configuraveis.
function Write-AnimatedLine {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message,

        [System.ConsoleColor]$Color = [System.ConsoleColor]::Gray,

        [ValidateRange(0, 2000)]
        [int]$DelayMilliseconds = $OutputDelayMilliseconds
    )

    Write-Host -Object $Message -ForegroundColor $Color

    # Detalhes ocultos do console nao precisam do atraso visual.
    if ($DelayMilliseconds -gt 0 -and -not $script:DcaDetailHidden) {
        Start-Sleep -Milliseconds $DelayMilliseconds
    }
}

# Exibe um cabecalho de secao com largura fixa.
function Write-Section {
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Title,

        [switch]$NoLeadingBlank
    )

    if (-not $NoLeadingBlank) {
        Write-AnimatedLine ""
    }

    $titleText = $Title.Trim()

    if ($titleText.Length -gt 66) {
        $titleText = $titleText.Substring(0, 63) + "..."
    }

    $border = "+" + ("-" * 68) + "+"

    Write-AnimatedLine -Message $border -Color Gray
    Write-AnimatedLine -Message ("| {0,-66} |" -f $titleText) -Color White
    Write-AnimatedLine -Message $border -Color Gray
}

# Exibe resultados com atraso independente.
function Write-SearchResultLine {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Message,

        [System.ConsoleColor]$Color = [System.ConsoleColor]::Gray
    )

    $delay = [Math]::Max(
        0,
        [int]$script:SearchResultDelayMilliseconds
    )

    Write-AnimatedLine `
        -Message $Message `
        -Color $Color `
        -DelayMilliseconds $delay
}

# Aplica recuo, prefixo e cor padronizados.
function Write-DcaConsoleMessage {
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Message,

        [AllowEmptyString()]
        [string]$Prefix = "",

        [Parameter(Mandatory)]
        [System.ConsoleColor]$Color
    )

    Write-AnimatedLine `
        -Message ("  " + $Prefix + $Message) `
        -Color $Color
}

function Write-Success {
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Message
    )

    Write-DcaConsoleMessage `
        -Message $Message `
        -Color Green
}

function Write-Failure {
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Message
    )

    Write-DcaConsoleMessage `
        -Message $Message `
        -Prefix "Algo deu errado: " `
        -Color Red
}

function Write-Warn {
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Message
    )

    Write-DcaConsoleMessage `
        -Message $Message `
        -Prefix "Atencao: " `
        -Color Yellow
}

function Write-Info {
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Message
    )

    Write-DcaConsoleMessage `
        -Message $Message `
        -Color Gray
}