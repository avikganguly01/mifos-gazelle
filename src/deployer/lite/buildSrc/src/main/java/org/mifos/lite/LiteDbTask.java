package org.mifos.lite;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.util.List;
import org.gradle.api.DefaultTask;
import org.gradle.api.GradleException;
import org.gradle.api.provider.ListProperty;
import org.gradle.api.provider.Property;
import org.gradle.api.tasks.Input;
import org.gradle.api.tasks.TaskAction;

/** Creates ({@code mode=create}) or drops ({@code mode=drop}) the lite databases. */
public abstract class LiteDbTask extends DefaultTask {

    @Input
    public abstract Property<String> getMode();

    @Input
    public abstract ListProperty<String> getNames();

    @Input
    public abstract Property<String> getUrl();

    @Input
    public abstract Property<String> getUser();

    @TaskAction
    public void run() throws SQLException {
        String password = System.getenv("LITE_PG_PASSWORD");
        if (password == null || password.isEmpty()) {
            throw new GradleException("LITE_PG_PASSWORD is not set");
        }
        List<String> names = getNames().get();
        try (Connection admin = DriverManager.getConnection(getUrl().get(), getUser().get(), password)) {
            admin.setAutoCommit(true);
            if ("create".equals(getMode().get())) {
                List<String> created = LiteDb.create(admin, names);
                for (String n : names) {
                    getLogger().lifecycle("{}: {}", created.contains(n) ? "created" : "exists", n);
                }
            } else {
                LiteDb.drop(admin, names);
                names.forEach(n -> getLogger().lifecycle("dropped: {}", n));
            }
        }
    }
}
