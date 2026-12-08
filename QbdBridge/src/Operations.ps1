# Named operations: common QuickBooks reads and writes where the bridge knows the
# element order, so a caller can send fields in any order.
#
# QBXML is order-sensitive. These tables were written from the QBXML reference and
# have NOT yet been verified against a live QuickBooks. A wrong order makes
# QuickBooks reject the request with a parse error before anything is processed;
# it cannot cause a partial or wrong write. Anything not covered here can be sent
# through qbd_query / qbd_write with the caller controlling the order.

$script:QbdOrder = @{
    Ref     = 'ListID', 'FullName'
    Address = 'Addr1', 'Addr2', 'Addr3', 'Addr4', 'Addr5', 'City', 'State', 'PostalCode', 'Country', 'Note'

    # ---- query filters -------------------------------------------------------
    NameFilter              = 'MatchCriterion', 'Name'
    NameRangeFilter         = 'FromName', 'ToName'
    TotalBalanceFilter      = 'Operator', 'Amount'
    ModifiedDateRangeFilter = 'FromModifiedDate', 'ToModifiedDate'
    TxnDateRangeFilter      = 'FromTxnDate', 'ToTxnDate', 'DateMacro'
    RefListFilter           = 'ListID', 'FullName', 'ListIDWithChildren', 'FullNameWithChildren'
    RefNumberFilter         = 'MatchCriterion', 'RefNumber'
    RefNumberRangeFilter    = 'FromRefNumber', 'ToRefNumber'
    ReportPeriod            = 'FromReportDate', 'ToReportDate'

    EmptyQuery      = @()
    AccountQuery    = 'ListID', 'FullName', 'MaxReturned', 'ActiveStatus', 'FromModifiedDate', 'ToModifiedDate', 'NameFilter', 'NameRangeFilter', 'AccountType', 'CurrencyFilter', 'IncludeRetElement', 'OwnerID'
    EntityQuery     = 'ListID', 'FullName', 'MaxReturned', 'ActiveStatus', 'FromModifiedDate', 'ToModifiedDate', 'NameFilter', 'NameRangeFilter', 'TotalBalanceFilter', 'CurrencyFilter', 'ClassFilter', 'IncludeRetElement', 'OwnerID'
    SimpleListQuery = 'ListID', 'FullName', 'MaxReturned', 'ActiveStatus', 'FromModifiedDate', 'ToModifiedDate', 'NameFilter', 'NameRangeFilter', 'IncludeRetElement', 'OwnerID'
    TxnQuery        = 'TxnID', 'RefNumber', 'RefNumberCaseSensitive', 'MaxReturned', 'ModifiedDateRangeFilter', 'TxnDateRangeFilter', 'EntityFilter', 'AccountFilter', 'RefNumberFilter', 'RefNumberRangeFilter', 'CurrencyFilter', 'PaidStatus', 'IncludeLineItems', 'IncludeLinkedTxns', 'IncludeRetElement', 'OwnerID'

    GeneralDetailReport  = 'GeneralDetailReportType', 'DisplayReport', 'ReportPeriod', 'ReportDateMacro', 'ReportAccountFilter', 'ReportEntityFilter', 'ReportItemFilter', 'ReportClassFilter', 'ReportTxnTypeFilter', 'ReportModifiedDateRangeFilter', 'ReportModifiedDateRangeMacro', 'ReportDetailLevelFilter', 'ReportPostingStatusFilter', 'SummarizeRowsBy', 'IncludeColumn', 'IncludeAccounts', 'ReportOpenBalanceAsOf', 'ReportBasis'
    GeneralSummaryReport = 'GeneralSummaryReportType', 'DisplayReport', 'ReportPeriod', 'ReportDateMacro', 'ReportAccountFilter', 'ReportEntityFilter', 'ReportItemFilter', 'ReportClassFilter', 'ReportTxnTypeFilter', 'ReportModifiedDateRangeFilter', 'ReportModifiedDateRangeMacro', 'ReportDetailLevelFilter', 'ReportPostingStatusFilter', 'SummarizeColumnsBy', 'IncludeSubcolumns', 'ReportCalendar', 'ReturnRows', 'ReturnColumns', 'ReportBasis'

    # ---- list writes ---------------------------------------------------------
    AccountAdd  = 'Name', 'IsActive', 'ParentRef', 'AccountType', 'AccountNumber', 'BankNumber', 'Desc', 'OpenBalance', 'OpenBalanceDate', 'SalesTaxCodeRef', 'TaxLineID', 'CurrencyRef'
    ClassAdd    = 'Name', 'IsActive', 'ParentRef'
    CustomerAdd = 'Name', 'IsActive', 'ClassRef', 'ParentRef', 'CompanyName', 'Salutation', 'FirstName', 'MiddleName', 'LastName', 'JobTitle', 'BillAddress', 'ShipAddress', 'Phone', 'AltPhone', 'Fax', 'Email', 'Cc', 'Contact', 'AltContact', 'CustomerTypeRef', 'TermsRef', 'SalesRepRef', 'OpenBalance', 'OpenBalanceDate', 'SalesTaxCodeRef', 'ItemSalesTaxRef', 'ResaleNumber', 'AccountNumber', 'CreditLimit', 'PreferredPaymentMethodRef', 'JobStatus', 'JobStartDate', 'JobProjectedEndDate', 'JobEndDate', 'JobDesc', 'JobTypeRef', 'Notes', 'PreferredDeliveryMethod', 'PriceLevelRef', 'ExternalGUID', 'CurrencyRef'
    CustomerMod = 'ListID', 'EditSequence', 'Name', 'IsActive', 'ClassRef', 'ParentRef', 'CompanyName', 'Salutation', 'FirstName', 'MiddleName', 'LastName', 'JobTitle', 'BillAddress', 'ShipAddress', 'Phone', 'AltPhone', 'Fax', 'Email', 'Cc', 'Contact', 'AltContact', 'CustomerTypeRef', 'TermsRef', 'SalesRepRef', 'SalesTaxCodeRef', 'ItemSalesTaxRef', 'ResaleNumber', 'AccountNumber', 'CreditLimit', 'PreferredPaymentMethodRef', 'JobStatus', 'JobStartDate', 'JobProjectedEndDate', 'JobEndDate', 'JobDesc', 'JobTypeRef', 'Notes', 'PreferredDeliveryMethod', 'PriceLevelRef', 'CurrencyRef'
    VendorAdd   = 'Name', 'IsActive', 'ClassRef', 'CompanyName', 'Salutation', 'FirstName', 'MiddleName', 'LastName', 'JobTitle', 'VendorAddress', 'ShipAddress', 'Phone', 'AltPhone', 'Fax', 'Email', 'Cc', 'Contact', 'AltContact', 'NameOnCheck', 'AccountNumber', 'Notes', 'VendorTypeRef', 'TermsRef', 'CreditLimit', 'VendorTaxIdent', 'IsVendorEligibleFor1099', 'OpenBalance', 'OpenBalanceDate', 'BillingRateRef', 'ExternalGUID', 'PrefillAccountRef', 'CurrencyRef'
    VendorMod   = 'ListID', 'EditSequence', 'Name', 'IsActive', 'ClassRef', 'CompanyName', 'Salutation', 'FirstName', 'MiddleName', 'LastName', 'JobTitle', 'VendorAddress', 'ShipAddress', 'Phone', 'AltPhone', 'Fax', 'Email', 'Cc', 'Contact', 'AltContact', 'NameOnCheck', 'AccountNumber', 'Notes', 'VendorTypeRef', 'TermsRef', 'CreditLimit', 'VendorTaxIdent', 'IsVendorEligibleFor1099', 'BillingRateRef', 'PrefillAccountRef', 'CurrencyRef'

    # ---- transaction writes --------------------------------------------------
    JournalEntryAdd = 'TxnDate', 'RefNumber', 'IsAdjustment', 'IsHomeCurrencyAdjustment', 'IsAmountsEnteredInHomeCurrency', 'CurrencyRef', 'ExchangeRate', 'ExternalGUID', 'JournalDebitLine', 'JournalCreditLine'
    JournalLine     = 'TxnLineID', 'AccountRef', 'Amount', 'Memo', 'EntityRef', 'ClassRef', 'ItemSalesTaxRef', 'BillableStatus'

    InvoiceAdd     = 'CustomerRef', 'ClassRef', 'ARAccountRef', 'TemplateRef', 'TxnDate', 'RefNumber', 'BillAddress', 'ShipAddress', 'IsPending', 'IsFinanceCharge', 'PONumber', 'TermsRef', 'DueDate', 'SalesRepRef', 'FOB', 'ShipDate', 'ShipMethodRef', 'ItemSalesTaxRef', 'Memo', 'CustomerMsgRef', 'IsToBePrinted', 'IsToBeEmailed', 'CustomerSalesTaxCodeRef', 'Other', 'ExchangeRate', 'ExternalGUID', 'LinkToTxnID', 'InvoiceLineAdd'
    InvoiceLineAdd = 'ItemRef', 'Desc', 'Quantity', 'UnitOfMeasure', 'Rate', 'RatePercent', 'PriceLevelRef', 'ClassRef', 'Amount', 'InventorySiteRef', 'InventorySiteLocationRef', 'SerialNumber', 'LotNumber', 'ServiceDate', 'SalesTaxCodeRef', 'OverrideItemAccountRef', 'Other1', 'Other2'

    BillAdd        = 'VendorRef', 'VendorAddress', 'APAccountRef', 'TxnDate', 'DueDate', 'RefNumber', 'TermsRef', 'Memo', 'ExchangeRate', 'ExternalGUID', 'LinkToTxnID', 'ExpenseLineAdd', 'ItemLineAdd'
    CheckAdd       = 'AccountRef', 'PayeeEntityRef', 'RefNumber', 'TxnDate', 'Memo', 'Address', 'IsToBePrinted', 'ExchangeRate', 'ExternalGUID', 'ExpenseLineAdd', 'ItemLineAdd'
    ExpenseLineAdd = 'AccountRef', 'Amount', 'Memo', 'CustomerRef', 'ClassRef', 'SalesTaxCodeRef', 'BillableStatus', 'SalesRepRef'
    ItemLineAdd    = 'ItemRef', 'InventorySiteRef', 'InventorySiteLocationRef', 'SerialNumber', 'LotNumber', 'Desc', 'Quantity', 'UnitOfMeasure', 'Cost', 'Amount', 'CustomerRef', 'ClassRef', 'SalesTaxCodeRef', 'BillableStatus', 'OverrideItemAccountRef', 'SalesRepRef'

    DepositAdd     = 'TxnDate', 'DepositToAccountRef', 'Memo', 'CashBackInfoAdd', 'CurrencyRef', 'ExchangeRate', 'ExternalGUID', 'DepositLineAdd'
    CashBackInfoAdd = 'AccountRef', 'Memo', 'Amount'
    DepositLineAdd = 'PaymentTxnID', 'PaymentTxnLineID', 'OverrideMemo', 'OverrideCheckNumber', 'OverrideClassRef', 'EntityRef', 'AccountRef', 'Memo', 'CheckNumber', 'PaymentMethodRef', 'ClassRef', 'Amount'

    ReceivePaymentAdd   = 'CustomerRef', 'ARAccountRef', 'TxnDate', 'RefNumber', 'TotalAmount', 'ExchangeRate', 'PaymentMethodRef', 'Memo', 'DepositToAccountRef', 'ExternalGUID', 'IsAutoApply', 'AppliedToTxnAdd'
    BillPaymentCheckAdd = 'PayeeEntityRef', 'APAccountRef', 'TxnDate', 'BankAccountRef', 'IsToBePrinted', 'RefNumber', 'Memo', 'ExchangeRate', 'ExternalGUID', 'AppliedToTxnAdd'
    AppliedToTxnAdd     = 'TxnID', 'PaymentAmount', 'SetCredit', 'DiscountAmount', 'DiscountAccountRef', 'DiscountClassRef'
    SetCredit           = 'CreditTxnID', 'AppliedAmount', 'Override'

    # ---- destructive ---------------------------------------------------------
    TxnVoid = 'TxnVoidType', 'TxnID'
    TxnDel  = 'TxnDelType', 'TxnID'
    ListDel = 'ListDelType', 'ListID'
}

# Which order table applies to a child element. Elements ending in "Ref" default to Ref.
$script:QbdElementSpec = @{
    BillAddress = 'Address'; ShipAddress = 'Address'; VendorAddress = 'Address'; Address = 'Address'
    NameFilter = 'NameFilter'; NameRangeFilter = 'NameRangeFilter'; TotalBalanceFilter = 'TotalBalanceFilter'
    ModifiedDateRangeFilter = 'ModifiedDateRangeFilter'; TxnDateRangeFilter = 'TxnDateRangeFilter'
    EntityFilter = 'RefListFilter'; AccountFilter = 'RefListFilter'; ClassFilter = 'RefListFilter'; CurrencyFilter = 'Ref'
    RefNumberFilter = 'RefNumberFilter'; RefNumberRangeFilter = 'RefNumberRangeFilter'
    ReportPeriod = 'ReportPeriod'
    JournalDebitLine = 'JournalLine'; JournalCreditLine = 'JournalLine'
    InvoiceLineAdd = 'InvoiceLineAdd'; ExpenseLineAdd = 'ExpenseLineAdd'; ItemLineAdd = 'ItemLineAdd'
    DepositLineAdd = 'DepositLineAdd'; CashBackInfoAdd = 'CashBackInfoAdd'
    AppliedToTxnAdd = 'AppliedToTxnAdd'; SetCredit = 'SetCredit'
}

function New-QbdOperation {
    param([string]$Request, [string]$Spec, [string]$Wrapper, [string]$Description)
    return [ordered]@{ request = $Request; spec = $Spec; wrapper = $Wrapper; description = $Description }
}

$script:QbdOperations = [ordered]@{
    'company.get'            = New-QbdOperation 'CompanyQueryRq' 'EmptyQuery' '' 'Company name, address, fiscal year and other company information.'
    'host.get'               = New-QbdOperation 'HostQueryRq' 'EmptyQuery' '' 'QuickBooks product, version and supported QBXML versions.'
    'account.query'          = New-QbdOperation 'AccountQueryRq' 'AccountQuery' '' 'Chart of accounts.'
    'customer.query'         = New-QbdOperation 'CustomerQueryRq' 'EntityQuery' '' 'Customers and jobs.'
    'vendor.query'           = New-QbdOperation 'VendorQueryRq' 'EntityQuery' '' 'Vendors.'
    'employee.query'         = New-QbdOperation 'EmployeeQueryRq' 'SimpleListQuery' '' 'Employees.'
    'item.query'             = New-QbdOperation 'ItemQueryRq' 'SimpleListQuery' '' 'Items of every type.'
    'class.query'            = New-QbdOperation 'ClassQueryRq' 'SimpleListQuery' '' 'Classes.'
    'terms.query'            = New-QbdOperation 'TermsQueryRq' 'SimpleListQuery' '' 'Payment terms.'
    'payment_method.query'   = New-QbdOperation 'PaymentMethodQueryRq' 'SimpleListQuery' '' 'Payment methods.'
    'invoice.query'          = New-QbdOperation 'InvoiceQueryRq' 'TxnQuery' '' 'Invoices.'
    'bill.query'             = New-QbdOperation 'BillQueryRq' 'TxnQuery' '' 'Vendor bills.'
    'check.query'            = New-QbdOperation 'CheckQueryRq' 'TxnQuery' '' 'Checks.'
    'deposit.query'          = New-QbdOperation 'DepositQueryRq' 'TxnQuery' '' 'Deposits.'
    'journal_entry.query'    = New-QbdOperation 'JournalEntryQueryRq' 'TxnQuery' '' 'General journal entries.'
    'receive_payment.query'  = New-QbdOperation 'ReceivePaymentQueryRq' 'TxnQuery' '' 'Customer payments.'
    'bill_payment_check.query' = New-QbdOperation 'BillPaymentCheckQueryRq' 'TxnQuery' '' 'Bill payments made by check.'
    'credit_memo.query'      = New-QbdOperation 'CreditMemoQueryRq' 'TxnQuery' '' 'Credit memos.'
    'sales_receipt.query'    = New-QbdOperation 'SalesReceiptQueryRq' 'TxnQuery' '' 'Sales receipts.'
    'vendor_credit.query'    = New-QbdOperation 'VendorCreditQueryRq' 'TxnQuery' '' 'Vendor credits.'
    'report.general_detail'  = New-QbdOperation 'GeneralDetailReportQueryRq' 'GeneralDetailReport' '' 'Detail reports. Set GeneralDetailReportType, for example GeneralLedger or JournalReport. DisplayReport defaults to false.'
    'report.general_summary' = New-QbdOperation 'GeneralSummaryReportQueryRq' 'GeneralSummaryReport' '' 'Summary reports. Set GeneralSummaryReportType, for example ProfitAndLossStandard, BalanceSheetStandard or TrialBalance. DisplayReport defaults to false.'

    'account.add'            = New-QbdOperation 'AccountAddRq' 'AccountAdd' 'AccountAdd' 'Add an account to the chart of accounts.'
    'class.add'              = New-QbdOperation 'ClassAddRq' 'ClassAdd' 'ClassAdd' 'Add a class.'
    'customer.add'           = New-QbdOperation 'CustomerAddRq' 'CustomerAdd' 'CustomerAdd' 'Add a customer or job.'
    'customer.update'        = New-QbdOperation 'CustomerModRq' 'CustomerMod' 'CustomerMod' 'Change a customer. Needs ListID and the current EditSequence from a query.'
    'vendor.add'             = New-QbdOperation 'VendorAddRq' 'VendorAdd' 'VendorAdd' 'Add a vendor.'
    'vendor.update'          = New-QbdOperation 'VendorModRq' 'VendorMod' 'VendorMod' 'Change a vendor. Needs ListID and the current EditSequence from a query.'
    'journal_entry.add'      = New-QbdOperation 'JournalEntryAddRq' 'JournalEntryAdd' 'JournalEntryAdd' 'Add a general journal entry. Debits must equal credits.'
    'invoice.add'            = New-QbdOperation 'InvoiceAddRq' 'InvoiceAdd' 'InvoiceAdd' 'Add an invoice.'
    'bill.add'               = New-QbdOperation 'BillAddRq' 'BillAdd' 'BillAdd' 'Add a vendor bill.'
    'check.add'              = New-QbdOperation 'CheckAddRq' 'CheckAdd' 'CheckAdd' 'Add a check.'
    'deposit.add'            = New-QbdOperation 'DepositAddRq' 'DepositAdd' 'DepositAdd' 'Add a deposit.'
    'receive_payment.add'    = New-QbdOperation 'ReceivePaymentAddRq' 'ReceivePaymentAdd' 'ReceivePaymentAdd' 'Record a customer payment.'
    'bill_payment_check.add' = New-QbdOperation 'BillPaymentCheckAddRq' 'BillPaymentCheckAdd' 'BillPaymentCheckAdd' 'Pay bills by check.'

    'transaction.void'       = New-QbdOperation 'TxnVoidRq' 'TxnVoid' '' 'Void a transaction. Needs allowDelete on the company.'
    'transaction.delete'     = New-QbdOperation 'TxnDelRq' 'TxnDel' '' 'Delete a transaction. Needs allowDelete on the company.'
    'list.delete'            = New-QbdOperation 'ListDelRq' 'ListDel' '' 'Delete a list record. Needs allowDelete on the company.'
}

function Get-QbdChildSpec {
    param([string]$ElementName)
    if ($script:QbdElementSpec.ContainsKey($ElementName)) { return $script:QbdElementSpec[$ElementName] }
    if ($ElementName -cmatch 'Ref$') { return 'Ref' }
    return $null
}

function ConvertTo-QbdOrderedFields {
    # Reorders an object's fields into QBXML order. Unknown fields are an error, so a
    # typo is caught here instead of being silently dropped.
    param($Value, [string]$SpecName, [string]$Path)
    if (-not (Test-QbdMap $Value)) { return $Value }
    $order = @($script:QbdOrder[$SpecName])
    $ordered = [ordered]@{}
    $given = @{}
    foreach ($entry in (Get-QbdMapEntries $Value)) {
        if ($entry.Key.StartsWith('@')) { $ordered[$entry.Key] = $entry.Value; continue }
        if ($order -cnotcontains $entry.Key) {
            throw (New-QbdError 'unknown_field' "Field '$($entry.Key)' is not known for $Path." ("Known fields, in QBXML order: " + ($order -join ', ') + ". For anything else use qbd_query or qbd_write with your own element order."))
        }
        $given[$entry.Key] = $entry.Value
    }
    foreach ($name in $order) {
        if (-not $given.ContainsKey($name)) { continue }
        $child = $given[$name]
        $childSpec = Get-QbdChildSpec $name
        if ($null -eq $childSpec) { $ordered[$name] = $child }
        elseif (Test-QbdList $child) {
            $list = New-Object 'System.Collections.Generic.List[object]'
            foreach ($item in $child) { $list.Add((ConvertTo-QbdOrderedFields $item $childSpec "$Path/$name")) }
            $ordered[$name] = $list
        }
        else { $ordered[$name] = ConvertTo-QbdOrderedFields $child $childSpec "$Path/$name" }
    }
    return $ordered
}

function New-QbdOperationRequest {
    # Turns { operation, data } into a request for New-QbdRequestDocument.
    param([string]$Operation, $Data, $RequestId)
    if (-not $script:QbdOperations.Contains($Operation)) {
        throw (New-QbdError 'unknown_operation' "Operation '$Operation' is not defined." 'Call qbd_list_operations for the list, or use qbd_query / qbd_write for any other QBXML request.')
    }
    $definition = $script:QbdOperations[$Operation]
    if ($null -eq $Data) { $Data = [ordered]@{} }
    if (-not (Test-QbdMap $Data)) { throw (New-QbdError 'invalid_request' 'data must be an object.') }
    $fields = ConvertTo-QbdOrderedFields $Data $definition.spec $Operation

    # Reports must never open a window in the QuickBooks UI during an unattended run.
    if ($definition.spec -like 'General*Report' -and -not $fields.Contains('DisplayReport')) {
        $withDefault = [ordered]@{}
        foreach ($key in @($fields.Keys)) {
            $withDefault[$key] = $fields[$key]
            if ($key -like 'General*ReportType') { $withDefault['DisplayReport'] = $false }
        }
        $fields = $withDefault
    }

    $attributes = [ordered]@{}
    $body = [ordered]@{}
    foreach ($key in @($fields.Keys)) {
        if ($key.StartsWith('@')) { $attributes[$key] = $fields[$key] } else { $body[$key] = $fields[$key] }
    }
    if ($definition.wrapper) { $body = [ordered]@{ $definition.wrapper = $body } }
    return [ordered]@{ type = $definition.request; requestID = $RequestId; attributes = $attributes; body = $body }
}

function Get-QbdOperationCatalog {
    $catalog = New-Object 'System.Collections.Generic.List[object]'
    foreach ($name in $script:QbdOperations.Keys) {
        $definition = $script:QbdOperations[$name]
        $fields = New-Object 'System.Collections.Generic.List[object]'
        foreach ($field in @($script:QbdOrder[$definition.spec])) {
            $childSpec = Get-QbdChildSpec $field
            if ($childSpec) { $fields.Add([ordered]@{ name = $field; fields = @($script:QbdOrder[$childSpec]) }) }
            else { $fields.Add($field) }
        }
        $catalog.Add([ordered]@{
                operation   = $name
                kind        = Get-QbdRequestKind $definition.request
                qbxml       = $definition.request
                description = $definition.description
                fields      = $fields
            })
    }
    return $catalog
}
