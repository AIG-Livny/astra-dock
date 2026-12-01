# gdb init for AI debugging sessions (UTF-8, lives outside the repo).
# Loads the repo's .vscode/.gdbinit (CP866 std::string printers, `testline`) and
# adds helpers for driving gdb non-interactively. Idempotent: sourcing it twice
# in one gdb does not re-register the pretty printers.
#
# Used by /inside/scripts/astra-gdb-test and /inside/scripts/astra-gdb-batch.

set pagination off
set print pretty on
set print elements 200

python
import os
import gdb

if not getattr(gdb, 'astra_ai_gdbinit_loaded', False):
    gdb.execute('source ' + os.environ.get('APP_SRC_PATH', '/astra') + '/.vscode/.gdbinit')

    def _bytes_of(val):
        """Raw bytes of a std::string. The latin-1 round-trip avoids decode
        errors on CP866/UTF-8 payloads."""
        ptr = val['_M_dataplus']['_M_p']
        length = val['_M_string_length']
        return ptr.string(encoding='latin-1', length=length).encode('latin-1')

    class PrintUtf8(gdb.Command):
        """pstr <var> — print a std::string decoded as UTF-8. Server-side strings
        are UTF-8; the default printer decodes them as CP866 and shows escapes."""
        def __init__(self):
            super().__init__("pstr", gdb.COMMAND_USER)
        def invoke(self, arg, from_tty):
            print(_bytes_of(gdb.parse_and_eval(arg.strip())).decode('utf-8', 'replace'))

    class PrintCp866(gdb.Command):
        """pstr866 <var> — print a std::string decoded as CP866."""
        def __init__(self):
            super().__init__("pstr866", gdb.COMMAND_USER)
        def invoke(self, arg, from_tty):
            print(_bytes_of(gdb.parse_and_eval(arg.strip())).decode('cp866', 'replace'))

    class RipParamPrinter:
        """rip::BaseParameter<..., std::string> (AirlineCode_t, AirportCode_t,
        SubClass_t, ...): decode the wrapped std::string as CP866.
        Numeric instantiations (FlightNumber_t, PaxId_t, ...) print as numbers."""
        def __init__(self, val):
            self.val = val
        def to_string(self):
            try:
                inner = self.val['val_']
                if inner.type.code != gdb.TYPE_CODE_STRUCT:
                    return str(inner)
                return _bytes_of(inner).decode('cp866', 'replace')
            except Exception:
                return str(self.val)

    def _ai_printer(val):
        try:
            name = val.type.unqualified().strip_typedefs().name or ''
        except gdb.error:
            return None
        if name.startswith('rip::BaseParameter'):
            return RipParamPrinter(val)
        return None

    gdb.pretty_printers.append(_ai_printer)
    PrintUtf8()
    PrintCp866()
    gdb.astra_ai_gdbinit_loaded = True
end

