package org.mifos.lite;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.camunda.zeebe.model.bpmn.Bpmn;
import io.camunda.zeebe.model.bpmn.instance.Process;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

class LiteBpmnTest {

    @TempDir
    Path dir;

    private Path fixture(String fileName) throws IOException {
        Path f = dir.resolve(fileName);
        Bpmn.writeModelToFile(f.toFile(), Bpmn.createExecutableProcess("anything").startEvent()
                .serviceTask("t", t -> t.zeebeJobType("job-DFSPID")).endEvent().done());
        return f;
    }

    private static String processId(LiteBpmn.Resource r) {
        return Bpmn.readModelFromStream(new ByteArrayInputStream(r.bytes()))
                .getModelElementsByType(Process.class).iterator().next().getId();
    }

    @Test
    void tenantizesPerTenant() throws IOException {
        List<LiteBpmn.Resource> rs = LiteBpmn.tenantize(fixture("minimal_mock_fund_transfer-DFSPID.bpmn"),
                List.of("gorilla", "wakanda"));
        assertEquals(2, rs.size());
        assertEquals("minimal_mock_fund_transfer-gorilla.bpmn", rs.get(0).name());
        assertEquals("minimal_mock_fund_transfer-wakanda.bpmn", rs.get(1).name());
        assertEquals("minimal_mock_fund_transfer-gorilla", processId(rs.get(0)));
        String xml = new String(rs.get(0).bytes(), StandardCharsets.UTF_8);
        assertTrue(xml.contains("job-gorilla"));
        assertFalse(xml.contains("DFSPID"));
    }

    @Test
    void dashesInBaseBecomeUnderscores() throws IOException {
        List<LiteBpmn.Resource> rs = LiteBpmn.tenantize(fixture("inbound_transfer-mifos-DFSPID.bpmn"),
                List.of("gorilla"));
        assertEquals("inbound_transfer_mifos-gorilla", processId(rs.get(0)));
    }

    @Test
    void fileWithoutPlaceholderPassesThrough() throws IOException {
        Path f = fixture("gsma-p2p.bpmn");
        List<LiteBpmn.Resource> rs = LiteBpmn.tenantize(f, List.of("gorilla", "wakanda"));
        assertEquals(1, rs.size());
        assertEquals("gsma-p2p.bpmn", rs.get(0).name());
        assertArrayEquals(Files.readAllBytes(f), rs.get(0).bytes());
    }
}
