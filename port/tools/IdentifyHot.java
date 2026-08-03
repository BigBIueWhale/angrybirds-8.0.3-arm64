// IdentifyHot.java — identify the engine's hottest block by ANALYSIS, not symbol proximity (R353).
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.*;
import ghidra.program.model.symbol.*;
import ghidra.program.model.scalar.Scalar;

public class IdentifyHot extends GhidraScript {
    @Override public void run() throws Exception {
        long t = 0x75b970L;
        Address a = currentProgram.getAddressFactory().getDefaultAddressSpace().getAddress(t);
        Function f = getFunctionContaining(a);
        if (f == null) { println("HOT: no function containing 0x" + Long.toHexString(t)); return; }
        println("HOT entry=" + f.getEntryPoint() + " name=" + f.getName()
                + " size=" + f.getBody().getNumAddresses());
        // Callers, by reference — the thing symbols cannot give us here.
        int n = 0;
        for (Reference r : getReferencesTo(f.getEntryPoint())) {
            Function c = getFunctionContaining(r.getFromAddress());
            println("  CALLER " + r.getFromAddress() + "  in " + (c == null ? "?" : c.getName()));
            if (++n >= 12) break;
        }
        if (n == 0) println("  (no direct references to the entry — reached by fallthrough or tables)");
        // Distinctive constants inside the body: inflate/zlib use recognisable magic.
        Listing lst = currentProgram.getListing();
        InstructionIterator it = lst.getInstructions(f.getBody(), true);
        int printed = 0;
        while (it.hasNext() && printed < 24) {
            Instruction ins = it.next();
            for (int i = 0; i < ins.getNumOperands(); i++) {
                Object[] os = ins.getOpObjects(i);
                for (Object o : os) {
                    if (o instanceof Scalar) {
                        long v = ((Scalar) o).getUnsignedValue();
                        if (v > 0xff && v != 0xffffffffL) {
                            println("  CONST " + ins.getAddress() + "  0x" + Long.toHexString(v));
                            printed++;
                        }
                    }
                }
            }
        }
    }
}
