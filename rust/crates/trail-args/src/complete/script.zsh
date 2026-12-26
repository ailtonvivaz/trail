#compdef @NAME@

@COMPLETE@() {
    local -ar non_empty_completions=("${@:#(|:*)}")
    local -ar empty_completions=("${(M)@:#(|:*)}")
    _describe -V '' non_empty_completions -- empty_completions -P $'\'\''
}

@CUSTOM@() {
    local -a completions
    completions=("${(@f)"$("${command_name}" "${@}" "${command_line[@]}")"}")
    if [[ "${#completions[@]}" -gt 1 ]]; then
        @COMPLETE@ "${completions[@]:0:-1}"
    fi
}

@CURSOR@() {
    if [[ -z "${QIPREFIX}${IPREFIX}${PREFIX}" ]]; then
        printf 0
    else
        printf %s "${#${(z)LBUFFER}[-1]}"
    fi
}

@FUNCTIONS@if [[ "${funcstack[1]}" = @FUNCTION@ ]]; then
    @FUNCTION@ "${@}"
else
    compdef @FUNCTION@ @NAME@
fi