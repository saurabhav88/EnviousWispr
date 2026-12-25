import EnviousWisprCore
import EnviousWisprModelDelivery
import Foundation

/// Builds the launch configuration of one local polish model (#4473).
///
/// Arguments, in order: the logical model, the identity of the admitted artifact, the engine
/// executable, the admitted model file and the context capacity.
///
/// The runtime calls this once per launch with its own identity and the delivery adapter's
/// admitted values; the engine that serves the model supplies it. The runtime therefore names
/// no engine's command line and no engine type.
public typealias LocalPolishLaunchConfigurationFactory =
  @Sendable (
    LocalPolishModelID, ModelIdentity, URL, URL, Int
  ) -> LocalPolishProcessManager.Configuration
