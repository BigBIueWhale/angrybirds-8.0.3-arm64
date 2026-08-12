// FindWriter v3 — address-space independent. v2's control failed with "no function there" at
// 0x001da900, an address that IS a 20-byte exported symbol in the file. The cause is almost
// certainly that Ghidra REBASES the shared object, so file vaddrs are not Ghidra addresses.
// Fix: find everything by SYMBOL NAME, derive the base from the symbol we can verify by hand, and
// only then compute the flag's address in Ghidra's space. The control now proves the mapping.
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.*;
import ghidra.program.model.symbol.*;

public class FindWriter extends GhidraScript {
    @Override public void run() throws Exception {
        println("image base: " + currentProgram.getImageBase());
        Symbol s = null;
        SymbolIterator si = currentProgram.getSymbolTable().getSymbols(
                "Java_com_rovio_fusion_NativeApplication_nativeRenderThread");
        if (si.hasNext()) s = si.next();
        if (s == null) { println("SYMBOL NOT FOUND — cannot anchor the address space"); return; }
        Address entry = s.getAddress();
        println("nativeRenderThread symbol at " + entry + "  (file vaddr 0x001da900)");
        long delta = entry.getOffset() - 0x001da900L;
        println(String.format("=> Ghidra address = file vaddr + 0x%X", delta));

        println("--- POSITIVE CONTROL: its 5 instructions ---");
        Listing L = currentProgram.getListing();
        Address a = entry;
        for (int i = 0; i < 6; i++) {
            Instruction in = L.getInstructionAt(a);
            if (in == null) { println("  " + a + "  (no instruction — control FAILED)"); break; }
            StringBuilder rf = new StringBuilder();
            for (Reference r : in.getReferencesFrom()) rf.append(" -> ").append(r.getToAddress());
            println("  " + a + "  " + in + rf);
            a = a.add(in.getLength());
        }
        Address flag = toAddr(0x00ABB104L + delta);
        println("--- the flag, in Ghidra's space: " + flag + " ---");
        int n = 0;
        for (ReferenceIterator it = currentProgram.getReferenceManager().getReferencesTo(flag); it.hasNext(); ) {
            Reference r = it.next(); Function g = getFunctionContaining(r.getFromAddress());
            println("  " + r.getFromAddress() + "  " + r.getReferenceType() + "  in "
                    + (g == null ? "<none>" : g.getName())); n++;
        }
        println(n == 0 ? "  (no references — and the control above says whether to believe that)"
                       : ("  " + n + " reference(s)"));
    }
}
