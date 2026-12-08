# QBXML building, classification and response parsing. Pure functions: nothing
# in this file talks to QuickBooks.

$script:QbdArrayNames = '(Ret|Line)$'
$script:QbdDestructivePattern = '^(ListDel|TxnDel|TxnVoid|ListMerge|DataExtDel|DataExtDefDel)Rq$'

function ConvertTo-QbdScalarText {
    param($Value)
    $invariant = [Globalization.CultureInfo]::InvariantCulture
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-dd', $invariant) }
    if (($Value -is [double]) -or ($Value -is [single]) -or ($Value -is [decimal])) {
        return ([decimal]$Value).ToString($invariant)
    }
    return [Convert]::ToString($Value, $invariant)
}

function Add-QbdXmlContent {
    param([System.Xml.XmlDocument]$Doc, [System.Xml.XmlElement]$Parent, $Body)
    if ($null -eq $Body) { return }
    if (Test-QbdMap $Body) {
        foreach ($entry in (Get-QbdMapEntries $Body)) { Add-QbdXmlNode $Doc $Parent $entry.Key $entry.Value }
    }
    elseif (Test-QbdList $Body) {
        throw (New-QbdError 'invalid_request' "Element '$($Parent.LocalName)' got a list where an object or value was expected.")
    }
    else { $Parent.InnerText = ConvertTo-QbdScalarText $Body }
}

function Add-QbdXmlNode {
    # JSON to XML rules: object -> element with children in the given order; list -> the
    # element repeated; "@name" -> attribute; "#text" -> text; null -> omitted;
    # "" -> empty element (QuickBooks uses that to clear a field in a Mod request).
    param([System.Xml.XmlDocument]$Doc, [System.Xml.XmlElement]$Parent, [string]$Name, $Value)
    if ($null -eq $Value) { return }
    if ($Name.StartsWith('@')) {
        $attribute = $Name.Substring(1)
        if ($attribute -notmatch '^[A-Za-z][A-Za-z0-9]*$') { throw (New-QbdError 'invalid_request' "Invalid attribute name '$Name'.") }
        $Parent.SetAttribute($attribute, (ConvertTo-QbdScalarText $Value))
        return
    }
    if ($Name -eq '#text') {
        [void]$Parent.AppendChild($Doc.CreateTextNode((ConvertTo-QbdScalarText $Value)))
        return
    }
    if ($Name -notmatch '^[A-Za-z][A-Za-z0-9]*$') { throw (New-QbdError 'invalid_request' "Invalid element name '$Name'.") }
    if (Test-QbdList $Value) {
        foreach ($item in $Value) { Add-QbdXmlNode $Doc $Parent $Name $item }
        return
    }
    $element = $Doc.CreateElement($Name)
    [void]$Parent.AppendChild($element)
    Add-QbdXmlContent $Doc $element $Value
}

function New-QbdRequestDocument {
    # Builds <QBXML><QBXMLMsgsRq> from a list of { type, body, requestID, attributes }.
    param([object[]]$Requests, [string]$OnError = 'stopOnError')
    if ($OnError -notin @('stopOnError', 'continueOnError')) {
        throw (New-QbdError 'invalid_request' 'onError must be stopOnError or continueOnError. QuickBooks Desktop does not roll back a message set.')
    }
    $doc = New-Object System.Xml.XmlDocument
    $root = $doc.CreateElement('QBXML')
    [void]$doc.AppendChild($root)
    $messages = $doc.CreateElement('QBXMLMsgsRq')
    $messages.SetAttribute('onError', $OnError)
    [void]$root.AppendChild($messages)

    $index = 0
    foreach ($request in $Requests) {
        $index++
        $type = [string](Get-QbdProp $request 'type' '')
        if ($type -notmatch '^[A-Za-z][A-Za-z0-9]*Rq$') {
            throw (New-QbdError 'invalid_request' "Request $index has type '$type'. Use the full QBXML request name, for example CustomerQueryRq.")
        }
        $element = $doc.CreateElement($type)
        [void]$messages.AppendChild($element)
        $requestId = Get-QbdProp $request 'requestID'
        if ($null -eq $requestId -or "$requestId" -eq '') { $requestId = "$index" }
        $element.SetAttribute('requestID', [string]$requestId)
        $attributes = Get-QbdProp $request 'attributes'
        if ($null -ne $attributes) {
            foreach ($entry in (Get-QbdMapEntries $attributes)) { Add-QbdXmlNode $doc $element ('@' + $entry.Key.TrimStart('@')) $entry.Value }
        }
        Add-QbdXmlContent $doc $element (Get-QbdProp $request 'body')
    }
    if ($index -eq 0) { throw (New-QbdError 'invalid_request' 'At least one request is required.') }
    return $doc
}

function ConvertFrom-QbdRawRequest {
    # Accepts caller-written QBXML. Keeps only <QBXML><QBXMLMsgsRq>; the bridge supplies
    # its own XML declaration and qbxml version. DTDs and external entities are refused.
    param([string]$Qbxml)
    $settings = New-Object System.Xml.XmlReaderSettings
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $source = New-Object System.Xml.XmlDocument
    $source.XmlResolver = $null
    $reader = [System.Xml.XmlReader]::Create((New-Object IO.StringReader($Qbxml)), $settings)
    try { $source.Load($reader) }
    catch { throw (New-QbdError 'invalid_request' ("The qbxml text is not well-formed XML: " + $_.Exception.Message)) }
    finally { $reader.Close() }

    $root = $source.DocumentElement
    if ($null -eq $root -or $root.LocalName -cne 'QBXML') { throw (New-QbdError 'invalid_request' 'The qbxml root element must be QBXML.') }
    $children = @($root.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element })
    if ($children.Count -ne 1 -or $children[0].LocalName -cne 'QBXMLMsgsRq') {
        throw (New-QbdError 'invalid_request' 'QBXML must contain exactly one QBXMLMsgsRq element. Subscription and event message sets are not supported.')
    }
    $doc = New-Object System.Xml.XmlDocument
    $newRoot = $doc.CreateElement('QBXML')
    [void]$doc.AppendChild($newRoot)
    $messages = $doc.ImportNode($children[0], $true)
    [void]$newRoot.AppendChild($messages)
    $onError = $messages.GetAttribute('onError')
    if (-not $onError) { $messages.SetAttribute('onError', 'stopOnError') }
    elseif ($onError -notin @('stopOnError', 'continueOnError')) {
        throw (New-QbdError 'invalid_request' 'onError must be stopOnError or continueOnError.')
    }
    return $doc
}

function Get-QbdRequestNames {
    param([System.Xml.XmlDocument]$Doc)
    $names = New-Object 'System.Collections.Generic.List[string]'
    foreach ($node in $Doc.DocumentElement.FirstChild.ChildNodes) {
        if ($node.NodeType -eq [System.Xml.XmlNodeType]::Element) { $names.Add($node.LocalName) }
    }
    return $names.ToArray()
}

function Get-QbdRequestKind {
    # Default-deny: only names ending in QueryRq are reads. Everything else is a write.
    param([string]$Name)
    if ($Name -cmatch $script:QbdDestructivePattern) { return 'destructive' }
    if ($Name -cmatch 'QueryRq$') { return 'read' }
    return 'write'
}

function Format-QbdEnvelope {
    # Final text sent to QuickBooks. Non-ASCII characters become numeric references,
    # which the QuickBooks parser handles reliably.
    param([System.Xml.XmlDocument]$Doc, [string]$Version)
    $body = [regex]::Replace($Doc.DocumentElement.OuterXml, '[\uD800-\uDBFF][\uDC00-\uDFFF]|[^\x00-\x7E]', {
            param($m)
            if ($m.Value.Length -eq 2) { '&#{0};' -f [char]::ConvertToUtf32($m.Value, 0) }
            else { '&#{0};' -f [int][char]$m.Value }
        })
    return '<?xml version="1.0" encoding="utf-8"?><?qbxml version="' + $Version + '"?>' + $body
}

function ConvertFrom-QbdXmlElement {
    # XML to JSON-shaped data. Leaf -> string. Attributes -> "@name". Repeated elements,
    # and any element whose name ends in Ret or Line, are always lists.
    param([System.Xml.XmlElement]$Element)
    $map = [ordered]@{}
    foreach ($attribute in $Element.Attributes) { $map['@' + $attribute.Name] = $attribute.Value }
    $childCount = 0
    foreach ($node in $Element.ChildNodes) {
        if ($node.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
        $childCount++
        $name = $node.LocalName
        $value = ConvertFrom-QbdXmlElement $node
        if ($map.Contains($name)) {
            if ($map[$name] -is [System.Collections.Generic.List[object]]) { $map[$name].Add($value) }
            else {
                $list = New-Object 'System.Collections.Generic.List[object]'
                $list.Add($map[$name])
                $list.Add($value)
                $map[$name] = $list
            }
        }
        elseif ($name -cmatch $script:QbdArrayNames) {
            $list = New-Object 'System.Collections.Generic.List[object]'
            $list.Add($value)
            $map[$name] = $list
        }
        else { $map[$name] = $value }
    }
    if ($childCount -eq 0) {
        if ($Element.Attributes.Count -eq 0) { return $Element.InnerText }
        if ($Element.InnerText) { $map['#text'] = $Element.InnerText }
    }
    return $map
}

function ConvertFrom-QbdReport {
    # Flattens a ReportRet into columns and rows keyed by column title.
    param([System.Xml.XmlElement]$Report)
    $seen = @{}
    $columnById = [ordered]@{}
    foreach ($description in $Report.SelectNodes('ColDesc')) {
        $titles = @($description.SelectNodes('ColTitle') | ForEach-Object { $_.GetAttribute('value') } | Where-Object { $_ })
        $title = if ($titles.Count) { $titles -join ' / ' } else { 'Column ' + $description.GetAttribute('colID') }
        if ($seen.ContainsKey($title)) { $seen[$title]++; $title = "$title $($seen[$title])" } else { $seen[$title] = 1 }
        $columnById[$description.GetAttribute('colID')] = $title
    }
    $rows = New-Object 'System.Collections.Generic.List[object]'
    $data = $Report.SelectSingleNode('ReportData')
    if ($null -ne $data) {
        foreach ($row in $data.ChildNodes) {
            if ($row.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
            $cells = [ordered]@{}
            foreach ($cell in $row.SelectNodes('ColData')) {
                $id = $cell.GetAttribute('colID')
                $name = if ($columnById.Contains($id)) { $columnById[$id] } else { "Column $id" }
                $cells[$name] = $cell.GetAttribute('value')
            }
            $rowData = $row.SelectSingleNode('RowData')
            $rows.Add([ordered]@{
                    rowType   = $row.LocalName
                    rowNumber = $row.GetAttribute('rowNumber')
                    label     = if ($null -ne $rowData) { $rowData.GetAttribute('value') } else { '' }
                    cells     = $cells
                })
        }
    }
    $text = { param($name) $node = $Report.SelectSingleNode($name); if ($null -ne $node) { $node.InnerText } else { $null } }
    $columns = New-Object 'System.Collections.Generic.List[object]'
    foreach ($title in $columnById.Values) { $columns.Add($title) }
    return [ordered]@{
        title    = & $text 'ReportTitle'
        subtitle = & $text 'ReportSubtitle'
        basis    = & $text 'ReportBasis'
        columns  = $columns
        rowCount = $rows.Count
        rows     = $rows
    }
}

function ConvertFrom-QbdResponse {
    # Parses a QBXML response. ok is false when any response has severity Error.
    # statusCode 1 with severity Info means "no matching records", which is not an error.
    param([string]$Xml, [bool]$IncludeRawReport = $false)
    $doc = New-Object System.Xml.XmlDocument
    $doc.XmlResolver = $null
    try { $doc.LoadXml($Xml) }
    catch { throw (New-QbdError 'invalid_response' ("QuickBooks returned text that is not well-formed XML: " + $_.Exception.Message)) }
    $messages = $doc.SelectSingleNode('/QBXML/QBXMLMsgsRs')
    if ($null -eq $messages) { throw (New-QbdError 'invalid_response' 'The QuickBooks response has no QBXMLMsgsRs element.') }

    $ok = $true
    $responses = New-Object 'System.Collections.Generic.List[object]'
    foreach ($node in $messages.ChildNodes) {
        if ($node.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
        $statusCode = 0
        $hasStatus = [int]::TryParse($node.GetAttribute('statusCode'), [ref]$statusCode)
        $severity = $node.GetAttribute('statusSeverity')
        $response = [ordered]@{
            type           = $node.LocalName
            requestID      = $node.GetAttribute('requestID')
            statusCode     = if ($hasStatus) { $statusCode } else { $null }
            statusSeverity = $severity
            statusMessage  = $node.GetAttribute('statusMessage')
        }
        foreach ($optional in 'retCount', 'iteratorRemainingCount', 'iteratorID') {
            if ($node.HasAttribute($optional)) { $response[$optional] = $node.GetAttribute($optional) }
        }
        if (-not $hasStatus -or $severity -eq 'Error') { $ok = $false }

        $report = $node.SelectSingleNode('ReportRet')
        if ($null -ne $report) { $response.report = ConvertFrom-QbdReport $report }
        if ($null -eq $report -or $IncludeRawReport) {
            $data = ConvertFrom-QbdXmlElement $node
            if ($data -is [System.Collections.IDictionary]) {
                foreach ($key in @($data.Keys | Where-Object { $_.StartsWith('@') })) { $data.Remove($key) }
            }
            else { $data = [ordered]@{} }
            $response.data = $data
        }
        $responses.Add($response)
    }
    return [ordered]@{ ok = $ok; responses = $responses }
}
