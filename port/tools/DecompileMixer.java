// DecompileMixer.java — headless Ghidra: decompile the function containing the mixer's loop nest.
// R348. Three cheaper instruments failed to say whether the outer loop at 0x646970 iterates channels
// or voices (R338 unbuildable probe, R345 inert workload, R347b grep-finds-uses-not-definitions).
import ghidra.app.script.GhidraScript;
import ghidra.app.decompiler.*;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;

public class DecompileMixer extends GhidraScript {
    @Override public void run() throws Exception {
        long[] targets = { 0x646a10L, 0x646970L, 0x6468e0L };
        DecompInterface di = new DecompInterface();
        di.openProgram(currentProgram);
        for (long t : targets) {
            Address a = currentProgram.getAddressFactory().getDefaultAddressSpace().getAddress(t);
            Function f = getFunctionContaining(a);
            if (f == null) { println("NOFUNC at 0x" + Long.toHexString(t)); continue; }
            println("=== 0x" + Long.toHexString(t) + " is inside " + f.getName()
                    + " @ " + f.getEntryPoint() + " ===");
            DecompileResults r = di.decompileFunction(f, 120, monitor);
            if (r != null && r.decompileCompleted()) {
                println(r.getDecompiledFunction().getC());
            } else {
                println("DECOMPILE FAILED: " + (r == null ? "null" : r.getErrorMessage()));
            }
            break;   // the three addresses are in one function; one dump is enough
        }
        di.dispose();
    }
}
