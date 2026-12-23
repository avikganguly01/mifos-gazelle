package org.mifos.lite;

import io.camunda.zeebe.client.ZeebeClient;
import io.camunda.zeebe.client.api.response.DeploymentEvent;
import io.camunda.zeebe.model.bpmn.Bpmn;
import io.camunda.zeebe.model.bpmn.BpmnModelInstance;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import org.camunda.bpm.model.xml.instance.DomElement;

final class LiteBpmn {

    record Resource(String name, byte[] bytes) {}

    private LiteBpmn() {}

    /** Replays zeebe-ops' OperationsRouteBuilder.formatBpmn: one copy per tenant when the name has DFSPID. */
    static List<Resource> tenantize(Path bpmnFile, List<String> tenants) throws IOException {
        String fileName = bpmnFile.getFileName().toString();
        if (!fileName.contains("DFSPID")) {
            return List.of(new Resource(fileName, Files.readAllBytes(bpmnFile)));
        }
        String baseId = fileName.substring(0, fileName.indexOf("DFSPID") - 1).replace('-', '_');
        List<Resource> out = new ArrayList<>();
        for (String tenant : tenants) {
            String id = baseId + "-" + tenant;
            BpmnModelInstance model = Bpmn.readModelFromFile(bpmnFile.toFile()); // fresh copy per tenant
            DomElement process = model.getDocument().getRootElement().getChildElements().get(0);
            process.setAttribute("id", id);
            process.setAttribute("name", id);
            byte[] xml = Bpmn.convertToString(model).replace("DFSPID", tenant).getBytes(StandardCharsets.UTF_8);
            Bpmn.validateModel(Bpmn.readModelFromStream(new ByteArrayInputStream(xml)));
            out.add(new Resource(id + ".bpmn", xml));
        }
        return out;
    }

    static void deploy(String gatewayAddress, List<Resource> resources) {
        try (ZeebeClient client =
                ZeebeClient.newClientBuilder().gatewayAddress(gatewayAddress).usePlaintext().build()) {
            for (Resource r : resources) {
                DeploymentEvent e = client.newDeployResourceCommand()
                        .addResourceBytes(r.bytes(), r.name())
                        .send()
                        .join();
                System.out.println("deployed: " + r.name() + " key " + e.getKey());
            }
        }
    }
}
