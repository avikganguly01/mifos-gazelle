package org.mifos.lite;

import java.io.IOException;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import org.gradle.api.DefaultTask;
import org.gradle.api.provider.ListProperty;
import org.gradle.api.provider.Property;
import org.gradle.api.tasks.Input;
import org.gradle.api.tasks.TaskAction;

/** Deploys the listed BPMN files (tenant copies where the name has DFSPID) to the Zeebe gateway. */
public abstract class LiteDeployBpmnsTask extends DefaultTask {

    @Input
    public abstract Property<String> getGateway();

    /** Absolute paths. */
    @Input
    public abstract ListProperty<String> getFiles();

    @Input
    public abstract ListProperty<String> getTenants();

    @TaskAction
    public void run() throws IOException {
        List<LiteBpmn.Resource> resources = new ArrayList<>();
        for (String f : getFiles().get()) {
            resources.addAll(LiteBpmn.tenantize(Path.of(f), getTenants().get()));
        }
        LiteBpmn.deploy(getGateway().get(), resources);
    }
}
