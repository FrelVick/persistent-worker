@{
    Severity     = @('Error', 'Warning')
    # Each rule left out has its reason beside it.
    ExcludeRules = @(
        # stopping a process or pipe that is already gone is a success here, and the worker must outlive a bad client
        'PSAvoidUsingEmptyCatchBlock'
        # the caller is an agent without a console: nothing could answer -Confirm
        'PSUseShouldProcessForStateChangingFunctions'
        # $PwLastResult is documented as global
        'PSAvoidGlobalVars'
        # check.ps1 prints a report for people and returns only an exit code
        'PSAvoidUsingWriteHost'
    )
}
