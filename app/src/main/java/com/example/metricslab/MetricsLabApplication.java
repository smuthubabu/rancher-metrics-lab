package com.example.metricslab;

import io.micrometer.core.instrument.MeterRegistry;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.actuate.autoconfigure.metrics.MeterRegistryCustomizer;
import org.springframework.context.annotation.Bean;

/**
 * A deliberately abusable Spring Boot service.
 *
 * The point of this app is not to be good software - it is to let you cause,
 * on demand, each of the failure modes the dashboard is designed to catch, and
 * then watch the panels react in real time. See ChaosController.
 */
@SpringBootApplication
public class MetricsLabApplication {

    public static void main(String[] args) {
        SpringApplication.run(MetricsLabApplication.class, args);
    }

    /**
     * Stamps every metric with the pod name so the dashboard's `pod` grouping
     * works even before Prometheus relabelling gets involved. HOSTNAME is set
     * by Kubernetes to the pod name.
     */
    @Bean
    MeterRegistryCustomizer<MeterRegistry> commonTags() {
        String pod = System.getenv().getOrDefault("HOSTNAME", "local");
        return registry -> registry.config().commonTags("pod", pod);
    }
}
