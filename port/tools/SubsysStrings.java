// SubsysStrings.java — name the anonymous 0x755000-0x75c000 subsystem from the strings it reaches (R363).
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.*;
import ghidra.program.model.listing.*;
import ghidra.program.model.symbol.*;
import ghidra.program.model.data.StringDataType;

public class SubsysStrings extends GhidraScript {
    @Override public void run() throws Exception {
        AddressSpace sp = currentProgram.getAddressFactory().getDefaultAddressSpace();
        Address lo = sp.getAddress(0x755000L), hi = sp.getAddress(0x75c000L);
        Listing lst = currentProgram.getListing();
        int printed = 0;
        InstructionIterator it = lst.getInstructions(new AddressSet(lo, hi), true);
        while (it.hasNext() && printed < 40) {
            Instruction ins = it.next();
            for (Reference r : ins.getReferencesFrom()) {
                Address to = r.getToAddress();
                if (to == null) continue;
                Data d = getDataAt(to);
                if (d != null && d.getDataType() instanceof StringDataType) {
                    println("STR " + ins.getAddress() + " -> " + to + "  \"" + d.getValue() + "\"");
                    printed++;
                } else if (d != null && d.hasStringValue()) {
                    println("STR " + ins.getAddress() + " -> " + to + "  \"" + d.getValue() + "\"");
                    printed++;
                }
            }
        }
        if (printed == 0) println("NO string references found in 0x755000-0x75c000");
    }
}
