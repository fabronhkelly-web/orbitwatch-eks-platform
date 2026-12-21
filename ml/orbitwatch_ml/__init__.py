"""OrbitWatch orbit-anomaly model: data, features, training, evaluation, quality gate and
the signed model artifact. Shared by the training Job and the scorer (orbitwatch_anomaly).

This is unsupervised outlier scoring (IsolationForest). It flags orbits that look unusual for
their regime; it is not a proven manoeuvre detector. See docs/model-card.md.
"""

MODEL_NAME = "orbit-anomaly"
EXPERIMENT = "orbit-anomaly"
