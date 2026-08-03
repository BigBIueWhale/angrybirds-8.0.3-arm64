// TableXref.java — who references the function-pointer table at 0x00ab3fc0? (R359)
// eng.dis carries no literal pools, so PC-relative address formation is invisible to grep.
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.*;
import ghidra.program.model.symbol.*;

public class TableXref extends GhidraScript {
    @Override public void run() throws Exception {
        long[] probes = { 0x00ab3fc0L };
        for (long t : probes) {
            Address a = currentProgram.getAddressFactory().getDefaultAddressSpace().getAddress(t);
            println("=== refs to 0x" + Long.toHexString(t) + " ===");
            int n = 0;
            for (Reference r : getReferencesTo(a)) {
                Function c = getFunctionContaining(r.getFromAddress());
                println("  FROM " + r.getFromAddress() + " type=" + r.getReferenceType()
                        + " inFunc=" + (c == null ? "-" : c.getName() + "@" + c.getEntryPoint()));
                if (++n >= 15) break;
            }
            if (n == 0) println("  (none)");
            // What does the table contain, and who calls those entries?
            Data d = getDataAt(a);
            println("  dataAt=" + (d == null ? "undefined" : d.toString()));
        }
    }
}
