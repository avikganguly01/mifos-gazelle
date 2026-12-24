package org.mifos.lite;

import io.camunda.zeebe.client.ZeebeClient;
import io.camunda.zeebe.model.bpmn.Bpmn;
import io.camunda.zeebe.model.bpmn.BpmnModelInstance;
import java.time.Duration;
import java.util.List;
import java.util.Properties;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.common.serialization.StringDeserializer;
import org.gradle.api.DefaultTask;
import org.gradle.api.GradleException;
import org.gradle.api.provider.Property;
import org.gradle.api.tasks.Input;
import org.gradle.api.tasks.TaskAction;

/** Deploys a trivial process, starts one instance, and waits for an exported record on zeebe-export. */
public abstract class LiteSmokeTask extends DefaultTask {

    @Input
    public abstract Property<String> getGateway();

    @Input
    public abstract Property<String> getBootstrapServers();

    @TaskAction
    public void run() {
        BpmnModelInstance model = Bpmn.createExecutableProcess("lite_smoke").startEvent().endEvent().done();
        long instanceKey;
        try (ZeebeClient client = ZeebeClient.newClientBuilder()
                .gatewayAddress(getGateway().get())
                .usePlaintext()
                .build()) {
            client.newDeployResourceCommand().addProcessModel(model, "lite_smoke.bpmn").send().join();
            instanceKey = client.newCreateInstanceCommand().bpmnProcessId("lite_smoke").latestVersion().send().join()
                    .getProcessInstanceKey();
        }

        Properties props = new Properties();
        props.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, getBootstrapServers().get());
        props.put(ConsumerConfig.GROUP_ID_CONFIG, "lite-smoke-" + System.currentTimeMillis());
        props.put(ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "earliest");
        props.put(ConsumerConfig.KEY_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        props.put(ConsumerConfig.VALUE_DESERIALIZER_CLASS_CONFIG, StringDeserializer.class.getName());
        try (KafkaConsumer<String, String> consumer = new KafkaConsumer<>(props)) {
            consumer.subscribe(List.of("zeebe-export"));
            long deadline = System.nanoTime() + Duration.ofSeconds(60).toNanos();
            while (System.nanoTime() < deadline) {
                for (ConsumerRecord<String, String> r : consumer.poll(Duration.ofSeconds(1))) {
                    if (r.value() != null && r.value().contains(String.valueOf(instanceKey))) {
                        getLogger().lifecycle("exported record found on zeebe-export (offset {})", r.offset());
                        return;
                    }
                }
            }
        }
        throw new GradleException("no exported record reached zeebe-export within 60s");
    }
}
