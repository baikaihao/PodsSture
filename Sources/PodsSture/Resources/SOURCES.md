# PodsSture · Model sources

The bundled model uses only the earbud motion stream at inference time. Training used activity labels, motion signals and timing annotations from the following sources. This package contains trained parameters and no participant recordings.

## XRFv2 Plus

Fei Wang (2026). [XRFv2 Plus: A Multimodal Sensor-Vision-Language Dataset for Action Understanding](https://doi.org/10.5281/zenodo.20564312). [Kaggle release, version 4](https://www.kaggle.com/datasets/airslab2020/xrfv2-multimodal-tal-caption-qa-no-rgb) · [Project](https://github.com/airslab2020/XRFV2).

AirPods IMU samples and action annotations were aligned using pose timing. The project repository lists MIT for its code. We have not verified a separate permission statement covering the redistribution of trained parameters from the version 4 dataset.

## Multi-Gait

Zhuoli Wang and Yuta Sugiura (2024). [Step-Wise Annotated Multi-Gait IMU Dataset from Smartphone, Smartwatch, and Earbuds](https://doi.org/10.5281/zenodo.15393332). [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

Earbud signals and step annotations from a subset of recordings were used to train the gait classifier. Processing included time alignment, resampling, gravity removal and feature extraction.

## FlexiWear BodyNet

[FlexiWear BodyNet dataset, Suite-IN++](https://github.com/LannnSun/FlexiWear-bodynet-dataset). Only the additional stride classifier uses this source. Training used earbud sequences with approximate movement labels derived from the reference trajectory. The repository description does not establish separate redistribution terms for trained parameters.

## Distributed models

The temporal classifier uses XRFv2 Plus motion and pose-derived labels. The opening stride classifier combines XRFv2 Plus, Multi-Gait and FlexiWear BodyNet with simulated vibrations. The transition network uses XRFv2 Plus AirPods signals with action targets aligned to shoulder and hip motion during training. It uses only six-axis earbud data at inference. None of these models was fitted to personal app recordings.

- Version suffix for the complete bundle is `+transition1-14bee4be+review2-cad41e53+step1-9bdfd453`
- SHA-256 of `transition.psture` (six convolution layers in the format used by `Tools/export.py`'s `network` function) is `14bee4be741d1f0b5cc4ed9b310300d09443eb98c011a8deb93ff35ccf5453c7`
- SHA-256 of `review.psture` (PSTBOOT2) is `cad41e53bd67ee36e074eea9a48f3eb5294ca44ff8d24beaac8b322468ad176a`
- SHA-256 of `stride.psture` (PSTSTEP1) is `9bdfd453939afc0e66c987a48825cb5a73ecaee034ed7e096c97544abc5088d3`

### Base motion model

- Identifier `airpods-6x25-v1-35bd31b35d8ce6ad`
- Format `CHAIR6AX` v1
- SHA-256 of `ChairModel.bin` is `b2bbf67ad084823f77e7bb487f17fa87ac3fcce3874929ebc322be9ea054ad32`

The repository license covers the rights in this implementation and bundled parameters that the project authors can grant. It does not relicense any third-party dataset or imply endorsement by a dataset author.
