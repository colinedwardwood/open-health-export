// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

#if canImport(HealthKit)
@preconcurrency import HealthKit
import CoreDomain
import CoreTemporal
import EnginePorts
import Foundation
import MetricCatalog

enum AnchorCoding {
    static func encode(_ anchor: HKQueryAnchor) throws -> Data {
        let bytes = try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
        return AnchorToken(format: AnchorToken.currentFormat, bytes: bytes).envelope()
    }

    static func decode(_ data: Data) throws -> HKQueryAnchor? {
        if data.isEmpty { return nil }
        let token = try AnchorToken.fromEnvelope(data)
        guard token.format == AnchorToken.currentFormat else {
            throw AnchorTokenError.unsupportedFormat
        }
        if token.bytes.isEmpty { return nil }
        return try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: token.bytes)
    }
}

enum SampleConversion {
    static func formatUTC(_ date: Date) -> String {
        date.ISO8601Format()
    }

    static func parseUTC(_ string: String) -> Date? {
        UTCTimestamp.parse(string)
    }

    static func quantityType(for metric: MetricID) -> HKQuantityType? {
        guard let declaration = MetricCatalog.declaration(for: metric) else { return nil }
        let identifier = HKQuantityTypeIdentifier(rawValue: declaration.hkIdentifier)
        return HKQuantityType.quantityType(forIdentifier: identifier)
    }

    static func unit(for metric: MetricID) -> HKUnit {
        switch metric {
        case MetricCatalog.heartRate.id,
             MetricCatalog.respiratoryRate.id,
             MetricCatalog.restingHeartRate.id,
             MetricCatalog.walkingHeartRateAverage.id:
            return HKUnit.count().unitDivided(by: .minute())
        case MetricCatalog.activeEnergy.id, MetricCatalog.basalEnergy.id:
            return .kilocalorie()
        case MetricCatalog.bodyMass.id, MetricCatalog.leanBodyMass.id:
            return .gramUnit(with: .kilo)
        case MetricCatalog.height.id:
            return .meter()
        case MetricCatalog.oxygenSaturation.id, MetricCatalog.bodyFatPercentage.id:
            return .percent()
        case MetricCatalog.walkingRunningDistance.id,
             MetricCatalog.cyclingDistance.id,
             MetricCatalog.swimmingDistance.id,
             MetricCatalog.wheelchairDistance.id:
            return .meter()
        case MetricCatalog.vo2Max.id:
            return HKUnit.literUnit(with: .milli).unitDivided(by: .gramUnit(with: .kilo).unitMultiplied(by: .minute()))
        case MetricCatalog.bloodGlucose.id:
            return HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci))
        case MetricCatalog.exerciseTime.id,
             MetricCatalog.standTime.id,
             MetricCatalog.timeInDaylight.id,
             MetricCatalog.appleMoveTime.id:
            return .minute()
        case MetricCatalog.heartRateVariabilitySDNN.id:
            return .secondUnit(with: .milli)
        case MetricCatalog.bodyTemperature.id, MetricCatalog.basalBodyTemperature.id:
            return .degreeCelsius()
        case MetricCatalog.dietaryWater.id:
            return .literUnit(with: .milli)
        case MetricCatalog.bloodPressureSystolic.id, MetricCatalog.bloodPressureDiastolic.id:
            return .millimeterOfMercury()
        case MetricCatalog.walkingSpeed.id,
             MetricCatalog.runningSpeed.id,
             MetricCatalog.cyclingSpeed.id,
             MetricCatalog.stairAscentSpeed.id:
            return HKUnit.meter().unitDivided(by: .second())
        case MetricCatalog.environmentalAudioExposure.id:
            return .decibelAWeightedSoundPressureLevel()
        case MetricCatalog.physicalEffort.id:
            return HKUnit.kilocalorie().unitDivided(
                by: .gramUnit(with: .kilo).unitMultiplied(by: .hour())
            )
        default:
            return catalogUnit(for: metric)
        }
    }

    static func catalogUnit(for metric: MetricID) -> HKUnit {
        let symbol = MetricCatalog.declaration(for: metric)?.canonicalUnit.symbol ?? "count"
        switch symbol {
        case "count":
            return .count()
        case "g":
            return .gram()
        case "kcal":
            return .kilocalorie()
        case "km", "m":
            return .meter()
        case "m/s":
            return HKUnit.meter().unitDivided(by: .second())
        case "count/min":
            return HKUnit.count().unitDivided(by: .minute())
        case "%":
            return .percent()
        case "degC":
            return .degreeCelsius()
        case "W":
            return .watt()
        case "L":
            return .liter()
        case "L/min":
            return HKUnit.liter().unitDivided(by: .minute())
        case "dBASPL":
            return .decibelAWeightedSoundPressureLevel()
        case "ms":
            return .secondUnit(with: .milli)
        case "mcS":
            return .siemenUnit(with: .micro)
        case "IU":
            return .internationalUnit()
        case "appleEffortScore":
            if #available(iOS 18.0, macOS 15.0, *) {
                return .appleEffortScore()
            }
            return .count()
        default:
            return .count()
        }
    }

    static func canonicalValue(_ hkValue: Double, metric: MetricID) -> Double {
        switch MetricCatalog.declaration(for: metric)?.wireUnit {
        case "%":
            return hkValue * 100
        case "km":
            return hkValue / 1000
        default:
            return hkValue
        }
    }

    /// Must run inside the HealthKit query callback, before any continuation resumes.
    static func record(
        from sample: HKQuantitySample,
        metric: MetricID,
        context: TemporalContext
    ) -> SampleRecord {
        let unit = unit(for: metric)
        let offset = context.timeZone().secondsFromGMT(for: sample.startDate) / 60
        let canonical = MetricCatalog.declaration(for: metric)?.canonicalUnit
            ?? CanonicalUnit(symbol: unit.unitString)
        let sourceRevision = sample.sourceRevision
        let source = SampleSourceIdentity(
            name: sourceRevision.source.name,
            bundleIdentifier: sourceRevision.source.bundleIdentifier,
            productType: sourceRevision.productType
        )
        let device = sample.device.map {
            SampleDevice(
                name: $0.name,
                manufacturer: $0.manufacturer,
                model: $0.model,
                hardwareVersion: $0.hardwareVersion,
                softwareVersion: $0.softwareVersion
            )
        }
        let wasUserEntered = (sample.metadata?[HKMetadataKeyWasUserEntered] as? NSNumber)?
            .boolValue
        return SampleRecord(
            key: RecordKey(uuid: sample.uuid.uuidString),
            metric: metric,
            start: formatUTC(sample.startDate),
            end: formatUTC(sample.endDate),
            timeZoneOffsetMinutes: offset,
            timeZoneSource: .deviceCurrent,
            value: canonicalValue(sample.quantity.doubleValue(for: unit), metric: metric),
            unit: canonical,
            observedAt: formatUTC(Date()),
            source: source,
            device: device,
            wasUserEntered: wasUserEntered
        )
    }

    static func tombstone(from deleted: HKDeletedObject, metric: MetricID) -> TombstoneRecord {
        TombstoneRecord(key: RecordKey(uuid: deleted.uuid.uuidString), metric: metric)
    }
}

enum CategoryConversion {
    static let sleepMetric = MetricID(rawValue: "sleep_analysis")
    static let identifiers: [MetricID: String] = [
        sleepMetric: "HKCategoryTypeIdentifierSleepAnalysis",
        MetricID(rawValue: "mindful_session"): "HKCategoryTypeIdentifierMindfulSession",
        MetricID(rawValue: "menstrual_flow"): "HKCategoryTypeIdentifierMenstrualFlow",
        MetricID(rawValue: "intermenstrual_bleeding"): "HKCategoryTypeIdentifierIntermenstrualBleeding",
        MetricID(rawValue: "infrequent_menstrual_cycles"): "HKCategoryTypeIdentifierInfrequentMenstrualCycles",
        MetricID(rawValue: "irregular_menstrual_cycles"): "HKCategoryTypeIdentifierIrregularMenstrualCycles",
        MetricID(rawValue: "persistent_intermenstrual_bleeding"): "HKCategoryTypeIdentifierPersistentIntermenstrualBleeding",
        MetricID(rawValue: "prolonged_menstrual_periods"): "HKCategoryTypeIdentifierProlongedMenstrualPeriods",
        MetricID(rawValue: "cervical_mucus_quality"): "HKCategoryTypeIdentifierCervicalMucusQuality",
        MetricID(rawValue: "ovulation_test_result"): "HKCategoryTypeIdentifierOvulationTestResult",
        MetricID(rawValue: "progesterone_test_result"): "HKCategoryTypeIdentifierProgesteroneTestResult",
        MetricID(rawValue: "pregnancy"): "HKCategoryTypeIdentifierPregnancy",
        MetricID(rawValue: "pregnancy_test_result"): "HKCategoryTypeIdentifierPregnancyTestResult",
        MetricID(rawValue: "contraceptive"): "HKCategoryTypeIdentifierContraceptive",
        MetricID(rawValue: "lactation"): "HKCategoryTypeIdentifierLactation",
        MetricID(rawValue: "sexual_activity"): "HKCategoryTypeIdentifierSexualActivity",
        MetricID(rawValue: "high_heart_rate_event"): "HKCategoryTypeIdentifierHighHeartRateEvent",
        MetricID(rawValue: "low_heart_rate_event"): "HKCategoryTypeIdentifierLowHeartRateEvent",
        MetricID(rawValue: "irregular_heart_rhythm_event"): "HKCategoryTypeIdentifierIrregularHeartRhythmEvent",
        MetricID(rawValue: "audio_exposure_event"): "HKCategoryTypeIdentifierHeadphoneAudioExposureEvent",
        MetricID(rawValue: "environmental_audio_exposure_event"): "HKCategoryTypeIdentifierAudioExposureEvent",
        MetricID(rawValue: "handwashing_event"): "HKCategoryTypeIdentifierHandwashingEvent",
        MetricID(rawValue: "toothbrushing_event"): "HKCategoryTypeIdentifierToothbrushingEvent",
        MetricID(rawValue: "appetite_changes"): "HKCategoryTypeIdentifierAppetiteChanges",
        MetricID(rawValue: "bladder_incontinence"): "HKCategoryTypeIdentifierBladderIncontinence",
        MetricID(rawValue: "bloating"): "HKCategoryTypeIdentifierBloating",
        MetricID(rawValue: "chills"): "HKCategoryTypeIdentifierChills",
        MetricID(rawValue: "constipation"): "HKCategoryTypeIdentifierConstipation",
        MetricID(rawValue: "coughing"): "HKCategoryTypeIdentifierCoughing",
        MetricID(rawValue: "diarrhea"): "HKCategoryTypeIdentifierDiarrhea",
        MetricID(rawValue: "dizziness"): "HKCategoryTypeIdentifierDizziness",
        MetricID(rawValue: "dry_skin"): "HKCategoryTypeIdentifierDrySkin",
        MetricID(rawValue: "fatigue"): "HKCategoryTypeIdentifierFatigue",
        MetricID(rawValue: "fever"): "HKCategoryTypeIdentifierFever",
        MetricID(rawValue: "abdominal_cramps"): "HKCategoryTypeIdentifierAbdominalCramps",
        MetricID(rawValue: "acne"): "HKCategoryTypeIdentifierAcne",
        MetricID(rawValue: "apple_stand_hour"): "HKCategoryTypeIdentifierAppleStandHour",
        MetricID(rawValue: "apple_walking_steadiness_event"): "HKCategoryTypeIdentifierAppleWalkingSteadinessEvent",
        MetricID(rawValue: "bleeding_after_pregnancy"): "HKCategoryTypeIdentifierBleedingAfterPregnancy",
        MetricID(rawValue: "bleeding_during_pregnancy"): "HKCategoryTypeIdentifierBleedingDuringPregnancy",
        MetricID(rawValue: "breast_pain"): "HKCategoryTypeIdentifierBreastPain",
        MetricID(rawValue: "chest_tightness_or_pain"): "HKCategoryTypeIdentifierChestTightnessOrPain",
        MetricID(rawValue: "fainting"): "HKCategoryTypeIdentifierFainting",
        MetricID(rawValue: "generalized_body_ache"): "HKCategoryTypeIdentifierGeneralizedBodyAche",
        MetricID(rawValue: "hair_loss"): "HKCategoryTypeIdentifierHairLoss",
        MetricID(rawValue: "headache"): "HKCategoryTypeIdentifierHeadache",
        MetricID(rawValue: "heartburn"): "HKCategoryTypeIdentifierHeartburn",
        MetricID(rawValue: "hot_flashes"): "HKCategoryTypeIdentifierHotFlashes",
        MetricID(rawValue: "hypertension_event"): "HKCategoryTypeIdentifierHypertensionEvent",
        MetricID(rawValue: "loss_of_smell"): "HKCategoryTypeIdentifierLossOfSmell",
        MetricID(rawValue: "loss_of_taste"): "HKCategoryTypeIdentifierLossOfTaste",
        MetricID(rawValue: "low_cardio_fitness_event"): "HKCategoryTypeIdentifierLowCardioFitnessEvent",
        MetricID(rawValue: "lower_back_pain"): "HKCategoryTypeIdentifierLowerBackPain",
        MetricID(rawValue: "memory_lapse"): "HKCategoryTypeIdentifierMemoryLapse",
        MetricID(rawValue: "mood_changes"): "HKCategoryTypeIdentifierMoodChanges",
        MetricID(rawValue: "nausea"): "HKCategoryTypeIdentifierNausea",
        MetricID(rawValue: "night_sweats"): "HKCategoryTypeIdentifierNightSweats",
        MetricID(rawValue: "pelvic_pain"): "HKCategoryTypeIdentifierPelvicPain",
        MetricID(rawValue: "rapid_pounding_or_fluttering_heartbeat"): "HKCategoryTypeIdentifierRapidPoundingOrFlutteringHeartbeat",
        MetricID(rawValue: "runny_nose"): "HKCategoryTypeIdentifierRunnyNose",
        MetricID(rawValue: "shortness_of_breath"): "HKCategoryTypeIdentifierShortnessOfBreath",
        MetricID(rawValue: "sinus_congestion"): "HKCategoryTypeIdentifierSinusCongestion",
        MetricID(rawValue: "skipped_heartbeat"): "HKCategoryTypeIdentifierSkippedHeartbeat",
        MetricID(rawValue: "sleep_apnea_event"): "HKCategoryTypeIdentifierSleepApneaEvent",
        MetricID(rawValue: "sleep_changes"): "HKCategoryTypeIdentifierSleepChanges",
        MetricID(rawValue: "sore_throat"): "HKCategoryTypeIdentifierSoreThroat",
        MetricID(rawValue: "vaginal_dryness"): "HKCategoryTypeIdentifierVaginalDryness",
        MetricID(rawValue: "vomiting"): "HKCategoryTypeIdentifierVomiting",
        MetricID(rawValue: "wheezing"): "HKCategoryTypeIdentifierWheezing",
    ]

    static func categoryType(for metric: MetricID) -> HKCategoryType? {
        guard let identifier = identifiers[metric] else { return nil }
        return HKCategoryType.categoryType(
            forIdentifier: HKCategoryTypeIdentifier(rawValue: identifier)
        )
    }

    static func record(
        from sample: HKCategorySample,
        metric: MetricID,
        context: TemporalContext
    ) -> CategoryRecord {
        let sourceRevision = sample.sourceRevision
        let source = SampleSourceIdentity(
            name: sourceRevision.source.name,
            bundleIdentifier: sourceRevision.source.bundleIdentifier,
            productType: sourceRevision.productType
        )
        let device = sample.device.map {
            SampleDevice(
                name: $0.name,
                manufacturer: $0.manufacturer,
                model: $0.model,
                hardwareVersion: $0.hardwareVersion,
                softwareVersion: $0.softwareVersion
            )
        }
        return CategoryRecord(
            key: RecordKey(uuid: sample.uuid.uuidString),
            metric: metric,
            healthKitIdentifier: sample.categoryType.identifier,
            start: SampleConversion.formatUTC(sample.startDate),
            end: SampleConversion.formatUTC(sample.endDate),
            timeZoneOffsetMinutes: context.timeZone().secondsFromGMT(
                for: sample.startDate
            ) / 60,
            timeZoneSource: .deviceCurrent,
            categoryValue: sample.value,
            categoryName: metric == sleepMetric
                ? sleepName(sample.value)
                : "raw_\(sample.value)",
            durationSeconds: sample.endDate.timeIntervalSince(sample.startDate),
            observedAt: SampleConversion.formatUTC(Date()),
            source: source,
            device: device,
            wasUserEntered:
                (sample.metadata?[HKMetadataKeyWasUserEntered] as? NSNumber)?.boolValue
        )
    }

    static func sleepName(_ value: Int) -> String {
        switch HKCategoryValueSleepAnalysis(rawValue: value) {
        case .inBed: "inBed"
        case .asleepUnspecified: "asleepUnspecified"
        case .awake: "awake"
        case .asleepCore: "asleepCore"
        case .asleepDeep: "asleepDeep"
        case .asleepREM: "asleepREM"
        case nil: "unknown_\(value)"
        @unknown default: "unknown_\(value)"
        }
    }
}

enum CorrelationConversion {
    static let bloodPressureMetric = MetricID(rawValue: "blood_pressure")

    static func isBloodPressureComponent(_ metric: MetricID) -> Bool {
        metric == MetricCatalog.bloodPressureSystolic.id
            || metric == MetricCatalog.bloodPressureDiastolic.id
    }

    static func correlationType(for metric: MetricID) -> HKCorrelationType? {
        guard metric == bloodPressureMetric else { return nil }
        return HKCorrelationType.correlationType(forIdentifier: .bloodPressure)
    }

    static func records(
        from correlation: HKCorrelation,
        metric: MetricID,
        context: TemporalContext
    ) -> (components: [SampleRecord], correlation: CorrelationRecord) {
        let components = correlation.objects.compactMap { object -> SampleRecord? in
            guard let quantity = object as? HKQuantitySample,
                  let declaration = MetricCatalog.all.first(where: {
                      $0.hkIdentifier == quantity.quantityType.identifier
                  })
            else { return nil }
            return SampleConversion.record(
                from: quantity,
                metric: declaration.id,
                context: context
            )
        }.sorted { $0.key.uuid < $1.key.uuid }
        let sourceRevision = correlation.sourceRevision
        let source = SampleSourceIdentity(
            name: sourceRevision.source.name,
            bundleIdentifier: sourceRevision.source.bundleIdentifier,
            productType: sourceRevision.productType
        )
        let device = correlation.device.map {
            SampleDevice(
                name: $0.name,
                manufacturer: $0.manufacturer,
                model: $0.model,
                hardwareVersion: $0.hardwareVersion,
                softwareVersion: $0.softwareVersion
            )
        }
        let componentRecords = components.map {
            CorrelationComponent(
                key: $0.key,
                metric: MetricID(
                    rawValue: MetricCatalog.declaration(for: $0.metric)?.wireId
                        ?? $0.metric.rawValue
                ),
                healthKitIdentifier:
                    MetricCatalog.declaration(for: $0.metric)?.hkIdentifier
                        ?? $0.metric.rawValue,
                value: $0.value,
                unit: $0.unit
            )
        }
        return (
            components,
            CorrelationRecord(
                key: RecordKey(uuid: correlation.uuid.uuidString),
                metric: metric,
                healthKitIdentifier: correlation.correlationType.identifier,
                correlationType: "bloodPressure",
                start: SampleConversion.formatUTC(correlation.startDate),
                end: SampleConversion.formatUTC(correlation.endDate),
                timeZoneOffsetMinutes: context.timeZone().secondsFromGMT(
                    for: correlation.startDate
                ) / 60,
                timeZoneSource: .deviceCurrent,
                components: componentRecords,
                observedAt: SampleConversion.formatUTC(Date()),
                source: source,
                device: device,
                wasUserEntered:
                    (correlation.metadata?[HKMetadataKeyWasUserEntered] as? NSNumber)?
                        .boolValue
            )
        )
    }
}

enum WorkoutConversion {
    static let metric = MetricID(rawValue: "workout")

    static func record(
        from workout: HKWorkout,
        context: TemporalContext,
        hasRoute: Bool = false,
        seriesIncluded: [String] = []
    ) -> WorkoutRecord {
        var totals: [String: WorkoutTotal] = [:]
        let energyType = HKQuantityType(.activeEnergyBurned)
        if let energy = workout.statistics(for: energyType)?.sumQuantity() {
            totals["active_energy"] = WorkoutTotal(
                value: energy.doubleValue(for: .kilocalorie()),
                unit: CanonicalUnit(symbol: "kcal"),
                statistic: .sum
            )
        }
        if let distance = workout.totalDistance {
            totals["distance"] = WorkoutTotal(
                value: distance.doubleValue(for: .meterUnit(with: .kilo)),
                unit: CanonicalUnit(symbol: "km"),
                statistic: .sum
            )
        }
        let sourceRevision = workout.sourceRevision
        return WorkoutRecord(
            key: RecordKey(uuid: workout.uuid.uuidString),
            activityType: activityName(workout.workoutActivityType),
            activityTypeRaw: Int(workout.workoutActivityType.rawValue),
            start: SampleConversion.formatUTC(workout.startDate),
            end: SampleConversion.formatUTC(workout.endDate),
            timeZoneOffsetMinutes: context.timeZone().secondsFromGMT(
                for: workout.startDate
            ) / 60,
            timeZoneSource: .deviceCurrent,
            durationSeconds: workout.duration,
            isIndoor:
                (workout.metadata?[HKMetadataKeyIndoorWorkout] as? NSNumber)?.boolValue,
            totals: totals,
            events: (workout.workoutEvents ?? []).map {
                WorkoutEventRecord(
                    timestamp: SampleConversion.formatUTC($0.dateInterval.start),
                    type: eventName($0.type),
                    durationSeconds: $0.dateInterval.duration
                )
            },
            hasRoute: hasRoute,
            seriesIncluded: seriesIncluded,
            observedAt: SampleConversion.formatUTC(Date()),
            source: SampleSourceIdentity(
                name: sourceRevision.source.name,
                bundleIdentifier: sourceRevision.source.bundleIdentifier,
                productType: sourceRevision.productType
            ),
            device: workout.device.map {
                SampleDevice(
                    name: $0.name,
                    manufacturer: $0.manufacturer,
                    model: $0.model,
                    hardwareVersion: $0.hardwareVersion,
                    softwareVersion: $0.softwareVersion
                )
            },
            wasUserEntered:
                (workout.metadata?[HKMetadataKeyWasUserEntered] as? NSNumber)?.boolValue
        )
    }

    static func activityName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: "running"
        case .walking: "walking"
        case .cycling: "cycling"
        case .swimming: "swimming"
        case .highIntensityIntervalTraining: "highIntensityIntervalTraining"
        case .traditionalStrengthTraining: "traditionalStrengthTraining"
        case .functionalStrengthTraining: "functionalStrengthTraining"
        case .yoga: "yoga"
        default: "raw_\(type.rawValue)"
        }
    }

    static func eventName(_ type: HKWorkoutEventType) -> String {
        switch type {
        case .pause: "pause"
        case .resume: "resume"
        case .lap: "lap"
        case .segment: "segment"
        case .marker: "marker"
        case .motionPaused: "motionPaused"
        case .motionResumed: "motionResumed"
        default: "raw_\(type.rawValue)"
        }
    }
}

enum ECGConversion {
    static let metric = MetricID(rawValue: "electrocardiogram")

    static func classificationName(_ value: HKElectrocardiogram.Classification) -> String {
        switch value {
        case .notSet: "notSet"
        case .sinusRhythm: "sinusRhythm"
        case .atrialFibrillation: "atrialFibrillation"
        case .inconclusiveLowHeartRate: "inconclusiveLowHeartRate"
        case .inconclusiveHighHeartRate: "inconclusiveHighHeartRate"
        case .inconclusivePoorReading: "inconclusivePoorReading"
        case .inconclusiveOther: "inconclusiveOther"
        case .unrecognized: "unrecognized"
        @unknown default: "unrecognized"
        }
    }

    static func record(
        from sample: HKElectrocardiogram,
        context: TemporalContext
    ) -> ECGRecord {
        ECGRecord(
            key: RecordKey(uuid: sample.uuid.uuidString),
            start: SampleConversion.formatUTC(sample.startDate),
            end: SampleConversion.formatUTC(sample.endDate),
            timeZoneOffsetMinutes: context.timeZone().secondsFromGMT(
                for: sample.startDate
            ) / 60,
            timeZoneSource: .deviceCurrent,
            classification: classificationName(sample.classification),
            averageHeartRate: sample.averageHeartRate?.doubleValue(
                for: HKUnit.count().unitDivided(by: .minute())
            ),
            samplingHz: sample.samplingFrequency?.doubleValue(for: .hertz()) ?? 0,
            voltageCount: sample.numberOfVoltageMeasurements,
            symptomsStatus: symptomsName(sample.symptomsStatus),
            observedAt: SampleConversion.formatUTC(Date()),
            source: sourceIdentity(sample.sourceRevision),
            device: deviceIdentity(sample.device),
            wasUserEntered:
                (sample.metadata?[HKMetadataKeyWasUserEntered] as? NSNumber)?.boolValue
        )
    }

    static func symptomsName(_ value: HKElectrocardiogram.SymptomsStatus) -> String {
        switch value {
        case .notSet: "notSet"
        case .none: "none"
        case .present: "present"
        @unknown default: "unknown"
        }
    }
}

enum AudiogramConversion {
    static let metric = MetricID(rawValue: "audiogram")

    static func record(
        from sample: HKAudiogramSample,
        context: TemporalContext
    ) -> AudiogramRecord {
        let unit = HKUnit.decibelHearingLevel()
        return AudiogramRecord(
            key: RecordKey(uuid: sample.uuid.uuidString),
            start: SampleConversion.formatUTC(sample.startDate),
            end: SampleConversion.formatUTC(sample.endDate),
            timeZoneOffsetMinutes: context.timeZone().secondsFromGMT(
                for: sample.startDate
            ) / 60,
            timeZoneSource: .deviceCurrent,
            sensitivityPoints: sample.sensitivityPoints.map {
                AudiogramSensitivityPoint(
                    frequencyHz: $0.frequency.doubleValue(for: .hertz()),
                    leftEarDbHL: $0.leftEarSensitivity?.doubleValue(for: unit),
                    rightEarDbHL: $0.rightEarSensitivity?.doubleValue(for: unit)
                )
            },
            observedAt: SampleConversion.formatUTC(Date()),
            source: sourceIdentity(sample.sourceRevision),
            device: deviceIdentity(sample.device),
            wasUserEntered:
                (sample.metadata?[HKMetadataKeyWasUserEntered] as? NSNumber)?.boolValue
        )
    }
}

@available(iOS 18.0, macOS 15.0, *)
enum StateOfMindConversion {
    static let metric = MetricID(rawValue: "state_of_mind")

    static func record(
        from sample: HKStateOfMind,
        context: TemporalContext
    ) -> StateOfMindRecord {
        StateOfMindRecord(
            key: RecordKey(uuid: sample.uuid.uuidString),
            start: SampleConversion.formatUTC(sample.startDate),
            end: SampleConversion.formatUTC(sample.endDate),
            timeZoneOffsetMinutes: context.timeZone().secondsFromGMT(
                for: sample.startDate
            ) / 60,
            timeZoneSource: .deviceCurrent,
            kindOfEntry: "raw_\(sample.kind.rawValue)",
            valence: sample.valence,
            valenceClassification: "raw_\(sample.valenceClassification.rawValue)",
            labels: sample.labels.map { "raw_\($0.rawValue)" },
            associations: sample.associations.map { "raw_\($0.rawValue)" },
            observedAt: SampleConversion.formatUTC(Date()),
            source: sourceIdentity(sample.sourceRevision),
            device: deviceIdentity(sample.device),
            wasUserEntered:
                (sample.metadata?[HKMetadataKeyWasUserEntered] as? NSNumber)?.boolValue
        )
    }
}

private func sourceIdentity(_ revision: HKSourceRevision) -> SampleSourceIdentity {
    SampleSourceIdentity(
        name: revision.source.name,
        bundleIdentifier: revision.source.bundleIdentifier,
        productType: revision.productType
    )
}

private func deviceIdentity(_ device: HKDevice?) -> SampleDevice? {
    device.map {
        SampleDevice(
            name: $0.name,
            manufacturer: $0.manufacturer,
            model: $0.model,
            hardwareVersion: $0.hardwareVersion,
            softwareVersion: $0.softwareVersion
        )
    }
}

public enum HealthKitSourceError: Error, Sendable, LocalizedError {
    case unavailable
    case unknownMetric(MetricID)
    case queryFailed(String)

    /// UX-7: never "error 0". The metric is named so a report says which type failed.
    public var errorDescription: String? {
        switch self {
        case .unavailable:
            "Apple Health isn't available on this device."
        case let .unknownMetric(metric):
            "This version can't read \(MetricCatalog.declaration(for: metric)?.displayName ?? metric.rawValue) from Apple Health."
        case let .queryFailed(reason):
            "Apple Health couldn't answer: \(reason)"
        }
    }

    static func classifiedQueryError(_ error: Error) -> any Error {
        let nsError = error as NSError
        if nsError.domain == HKErrorDomain {
            switch HKError.Code(rawValue: nsError.code) {
            case .errorDatabaseInaccessible:
                return DestinationSendError.deviceLocked
            case .errorHealthDataRestricted, .errorNotPermissibleForGuestUserMode:
                return DestinationSendError.healthDataRestricted
            case .errorAuthorizationNotDetermined:
                return SourceAccessNotDetermined()
            default:
                break
            }
        }
        return HealthKitQueryFailure(nsError)
    }
}

/// A HealthKit query failure that keeps HealthKit's own domain and code underneath, so the
/// journal names which query error it was (`ErrorCode.describe` reads underlying errors).
/// Only the domain and code are kept: HealthKit's user info can hold free text. Query
/// failures used to be thrown as `HealthKitSourceError.queryFailed`; catch this instead.
public struct HealthKitQueryFailure: Error, Sendable, LocalizedError, CustomNSError {
    public let reason: String
    public let domain: String
    public let code: Int

    init(_ error: NSError) {
        reason = error.localizedDescription
        domain = error.domain
        code = error.code
    }

    public var errorDescription: String? { HealthKitSourceError.queryFailed(reason).errorDescription }
    /// Spelled out so the journal code stays `HealthKitSource.HealthKitQueryFailure.1`.
    public static var errorDomain: String { "HealthKitSource.HealthKitQueryFailure" }
    public var errorCode: Int { 1 }
    public var errorUserInfo: [String: Any] { [NSUnderlyingErrorKey: NSError(domain: domain, code: code)] }
}

public enum HealthKitAuthorization {
    public static func objectType(for metric: MetricID) -> HKObjectType? {
        if let type = SampleConversion.quantityType(for: metric) {
            return type
        }
        if let type = CategoryConversion.categoryType(for: metric) {
            return type
        }
        if let type = CorrelationConversion.correlationType(for: metric) {
            return type
        }
        if metric == WorkoutConversion.metric {
            return HKWorkoutType.workoutType()
        }
        if metric == ECGConversion.metric {
            return HKObjectType.electrocardiogramType()
        }
        if metric == AudiogramConversion.metric {
            return HKObjectType.audiogramSampleType()
        }
        if let type = CharacteristicConversion.objectType(for: metric) {
            return type
        }
        if #available(iOS 18.0, macOS 15.0, *), metric == StateOfMindConversion.metric {
            return HKObjectType.stateOfMindType()
        }
        return nil
    }

    public static func readTypes(for metrics: [MetricID]) -> Set<HKObjectType> {
        Set(probeTypes(for: metrics).values)
    }

    /// Every type an export of `metrics` reads, keyed by the metric its records carry:
    /// each metric's own type, plus the blood-pressure correlation, whose pairing
    /// records are exported as `blood_pressure` when systolic or diastolic is selected.
    static func probeTypes(for metrics: [MetricID]) -> [MetricID: HKObjectType] {
        var types = Dictionary(
            metrics.compactMap { metric in objectType(for: metric).map { (metric, $0) } },
            uniquingKeysWith: { first, _ in first }
        )
        if metrics.contains(where: CorrelationConversion.isBloodPressureComponent),
           let pairing = HKCorrelationType.correlationType(forIdentifier: .bloodPressure)
        {
            types[CorrelationConversion.bloodPressureMetric] = pairing
        }
        return types
    }

    /// UX-05, #254: limited history is the only positively detectable HealthKit read
    /// restriction. On iOS 27 the person can share only the past 30 days;
    /// `earliestAuthorizedSampleDate(for:)` names, per type, the first day the app may
    /// read. Types with full history are left out, and before iOS 27 nothing is limited.
    /// The SDK header (HKHealthStore.h) says a type is returned "only when the caller has
    /// been granted limited read access to that type", so a date here is the person's
    /// choice, which they can change in Health, not a gap in the data.
    public static func earliestAuthorizedDays(
        for metrics: [MetricID],
        store: HKHealthStore = HKHealthStore(),
        context: TemporalContext = .utc
    ) async throws -> [MetricID: String] {
        guard HealthKitAvailability.isAvailable() else { return [:] }
        guard #available(iOS 27.0, macOS 27.0, *) else { return [:] }
        // Probe every type the export reads. A limit on the blood-pressure pairing is
        // reported as its own `blood_pressure` entry: the systolic and diastolic
        // readings themselves still export in full, only older pairings don't.
        let types = probeTypes(for: metrics)
        guard !types.isEmpty else { return [:] }
        let earliest = try await store.earliestAuthorizedSampleDate(for: Set(types.values))
        return limitedDays(types: types, earliest: earliest, context: context)
    }

    /// Which selected types Health limits, and from which day in `context`'s zone.
    /// Types Health leaves out of `earliest` have full history.
    static func limitedDays(
        types: [MetricID: HKObjectType],
        earliest: [HKObjectType: Date],
        context: TemporalContext
    ) -> [MetricID: String] {
        types.compactMapValues { type in earliest[type].map(context.day(of:)) }
    }

    public static func requestReadAccess(
        metrics: [MetricID],
        store: HKHealthStore = HKHealthStore()
    ) async throws {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        try await store.requestAuthorization(
            toShare: Set<HKSampleType>(),
            read: readTypes(for: metrics)
        )
    }
}

/// SEC-16: the slice of history one destination may read, start-inclusive and
/// end-exclusive. Unbounded is the default, which reads the whole store.
public struct HealthKitQueryWindow: Sendable, Equatable {
    public static let unbounded = HealthKitQueryWindow()

    public let startInclusive: Date?
    public let endExclusive: Date?

    public init(startInclusive: Date? = nil, endExclusive: Date? = nil) {
        self.startInclusive = startInclusive
        self.endExclusive = endExclusive
    }

    /// Reads the grant's dates only. Metric membership stays with the scope itself.
    public init(scope: DestinationExportScope) {
        guard scope.isConfigured else {
            // Defense in depth: even if a caller misses the engine scope gate, an
            // unconfigured destination must produce a zero-match HealthKit query.
            self.init(startInclusive: .distantFuture)
            return
        }
        self.init(
            startInclusive: scope.startInclusive,
            endExclusive: scope.endExclusive
        )
    }

    /// Earliest start and latest end across configured grants. An open end on any
    /// grant keeps the union open-ended so one HealthKit read covers every sink.
    public init(union scopes: [DestinationExportScope]) {
        let configured = scopes.filter(\.isConfigured)
        guard !configured.isEmpty else {
            self.init(startInclusive: .distantFuture)
            return
        }
        let start = configured.compactMap(\.startInclusive).min()
        let closedEnds = configured.compactMap(\.endExclusive)
        let end = closedEnds.count == configured.count ? closedEnds.max() : nil
        self.init(startInclusive: start, endExclusive: end)
    }

    public var isUnbounded: Bool {
        startInclusive == nil && endExclusive == nil
    }

    /// `nil` for an unbounded window: HealthKit reads an absent predicate as every
    /// sample, and `.strictStartDate` matches the scope's start-time semantics
    /// (`startDate >= startInclusive AND startDate < endExclusive`).
    public var samplePredicate: NSPredicate? {
        if isUnbounded { return nil }
        return HKQuery.predicateForSamples(
            withStart: startInclusive,
            end: endExclusive,
            options: .strictStartDate
        )
    }
}

/// Routes each metric to the HealthKit sample family that owns its anchored query.
///
/// Unchecked because `HKHealthStore` is not marked `Sendable`; Apple documents it as
/// thread-safe, and every other property is an immutable value.
public final class HealthKitAnchoredSource: SampleSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let context: TemporalContext
    private let limit: Int
    private let window: HealthKitQueryWindow

    public init(
        store: HKHealthStore = HKHealthStore(),
        context: TemporalContext,
        limit: Int = SamplePaging.defaultPageLimit,
        window: HealthKitQueryWindow = .unbounded
    ) {
        self.store = store
        self.context = context
        self.limit = limit
        self.window = window
    }

    public func page(metric: MetricID, afterAnchor: Data?) async throws -> SamplePage {
        if MetricCatalog.isCharacteristic(metric) {
            return SamplePage(
                samples: [],
                tombstones: [],
                metric: metric,
                anchorBlob: afterAnchor ?? Data(),
                observedThrough: Date(timeIntervalSince1970: 0),
                dayContext: context
            )
        }
        if SampleConversion.quantityType(for: metric) != nil {
            return try await HealthKitSampleSource(
                store: store,
                context: context,
                limit: limit,
                window: window
            ).page(metric: metric, afterAnchor: afterAnchor)
        }
        if CategoryConversion.categoryType(for: metric) != nil {
            return try await HealthKitCategorySource(
                store: store,
                context: context,
                limit: limit,
                window: window
            ).page(metric: metric, afterAnchor: afterAnchor)
        }
        if CorrelationConversion.correlationType(for: metric) != nil {
            return try await HealthKitCorrelationSource(
                store: store,
                context: context,
                limit: limit,
                window: window
            ).page(metric: metric, afterAnchor: afterAnchor)
        }
        return try await HealthKitStructuredSource(
            store: store,
            context: context,
            limit: limit,
            window: window
        ).page(metric: metric, afterAnchor: afterAnchor)
    }
}

/// Unchecked because `HKHealthStore` is not marked `Sendable`; Apple documents it as
/// thread-safe, and every other property is an immutable value.
public final class HealthKitStructuredSource: SampleSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let context: TemporalContext
    private let limit: Int
    private let window: HealthKitQueryWindow

    public init(
        store: HKHealthStore = HKHealthStore(),
        context: TemporalContext,
        limit: Int = SamplePaging.defaultPageLimit,
        window: HealthKitQueryWindow = .unbounded
    ) {
        self.store = store
        self.context = context
        self.limit = limit
        self.window = window
    }

    public func page(metric: MetricID, afterAnchor: Data?) async throws -> SamplePage {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        let type: HKSampleType
        if metric == WorkoutConversion.metric {
            type = HKWorkoutType.workoutType()
        } else if metric == ECGConversion.metric {
            type = HKObjectType.electrocardiogramType()
        } else if metric == AudiogramConversion.metric {
            type = HKObjectType.audiogramSampleType()
        } else if #available(iOS 18.0, macOS 15.0, *),
                  metric == StateOfMindConversion.metric {
            type = HKObjectType.stateOfMindType()
        } else {
            throw HealthKitSourceError.unknownMetric(metric)
        }

        let anchor = try afterAnchor.flatMap(AnchorCoding.decode)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: window.samplePredicate,
                anchor: anchor,
                limit: limit
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitSourceError.classifiedQueryError(error)
                    )
                    return
                }
                let input = samples ?? []
                let workouts = input.compactMap {
                    ($0 as? HKWorkout).map {
                        WorkoutConversion.record(from: $0, context: self.context)
                    }
                }
                let electrocardiograms = input.compactMap {
                    ($0 as? HKElectrocardiogram).map {
                        ECGConversion.record(from: $0, context: self.context)
                    }
                }
                let audiograms = input.compactMap {
                    ($0 as? HKAudiogramSample).map {
                        AudiogramConversion.record(from: $0, context: self.context)
                    }
                }
                var minds: [StateOfMindRecord] = []
                if #available(iOS 18.0, macOS 15.0, *) {
                    minds = input.compactMap {
                        ($0 as? HKStateOfMind).map {
                            StateOfMindConversion.record(from: $0, context: self.context)
                        }
                    }
                }
                let blob: Data
                do {
                    blob = try newAnchor.map(AnchorCoding.encode) ?? Data()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let latest = input.map(\.endDate).max()
                    ?? Date(timeIntervalSince1970: 0)
                continuation.resume(
                    returning: SamplePage(
                        samples: [],
                        workouts: workouts,
                        minds: minds,
                        electrocardiograms: electrocardiograms,
                        audiograms: audiograms,
                        tombstones: (deleted ?? []).map {
                            SampleConversion.tombstone(from: $0, metric: metric)
                        },
                        metric: metric,
                        anchorBlob: blob,
                        observedThrough: latest,
                        dayContext: self.context
                    )
                )
            }
            self.store.execute(query)
        }
    }
}

/// Unchecked because `HKHealthStore` is not marked `Sendable`; Apple documents it as
/// thread-safe, and every other property is an immutable value.
public final class HealthKitSampleSource: SampleSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let context: TemporalContext
    private let limit: Int
    private let window: HealthKitQueryWindow

    public init(
        store: HKHealthStore = HKHealthStore(),
        context: TemporalContext,
        limit: Int = SamplePaging.defaultPageLimit,
        window: HealthKitQueryWindow = .unbounded
    ) {
        self.store = store
        self.context = context
        self.limit = limit
        self.window = window
    }

    public func page(metric: MetricID, afterAnchor: Data?) async throws -> SamplePage {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        guard let type = SampleConversion.quantityType(for: metric) else {
            throw HealthKitSourceError.unknownMetric(metric)
        }
        let page = try await anchoredQuantityPage(
            metric: metric,
            type: type,
            afterAnchor: afterAnchor
        )
        guard CorrelationConversion.isBloodPressureComponent(metric) else {
            return page
        }
        let pairings = try await bloodPressurePairings(
            covering: page.samples,
            quantityType: type
        )
        return SamplePage(
            samples: page.samples,
            correlations: pairings,
            tombstones: page.tombstones,
            metric: page.metric,
            anchorBlob: page.anchorBlob,
            observedThrough: page.observedThrough,
            dayContext: context
        )
    }

    private func anchoredQuantityPage(
        metric: MetricID,
        type: HKQuantityType,
        afterAnchor: Data?
    ) async throws -> SamplePage {
        let anchor = try afterAnchor.flatMap(AnchorCoding.decode)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: window.samplePredicate,
                anchor: anchor,
                limit: limit
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitSourceError.classifiedQueryError(error)
                    )
                    return
                }
                // Convert before the continuation resumes — no HK* leaves this callback.
                let records = (samples ?? []).compactMap { sample -> SampleRecord? in
                    guard let quantity = sample as? HKQuantitySample else { return nil }
                    return SampleConversion.record(from: quantity, metric: metric, context: self.context)
                }
                let tombs = (deleted ?? []).map { SampleConversion.tombstone(from: $0, metric: metric) }
                let blob: Data
                do {
                    blob = try newAnchor.map(AnchorCoding.encode) ?? Data()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let latest = records.last.flatMap { SampleConversion.parseUTC($0.end) }
                    ?? Date(timeIntervalSince1970: 0)
                continuation.resume(
                    returning: SamplePage(
                        samples: records,
                        tombstones: tombs,
                        metric: metric,
                        anchorBlob: blob,
                        observedThrough: latest,
                        dayContext: self.context
                    )
                )
            }
            self.store.execute(query)
        }
    }

    /// ADR-6: pairing is a date-bounded lookup of correlations that contain this
    /// page's component samples. Anchoring `HKCorrelationType.bloodPressure` as
    /// well would double-deliver the same component `HKSample`s.
    private func bloodPressurePairings(
        covering samples: [SampleRecord],
        quantityType: HKQuantityType
    ) async throws -> [CorrelationRecord] {
        let uuids = Set(samples.compactMap { UUID(uuidString: $0.key.uuid) })
        guard !uuids.isEmpty,
              let correlationType = HKCorrelationType.correlationType(forIdentifier: .bloodPressure)
        else {
            return []
        }
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKCorrelationQuery(
                type: correlationType,
                predicate: window.samplePredicate,
                samplePredicates: [
                    quantityType: HKQuery.predicateForObjects(with: uuids)
                ]
            ) { _, correlations, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitSourceError.classifiedQueryError(error)
                    )
                    return
                }
                var unique: [String: CorrelationRecord] = [:]
                for correlation in correlations ?? [] {
                    let record = CorrelationConversion.records(
                        from: correlation,
                        metric: CorrelationConversion.bloodPressureMetric,
                        context: self.context
                    ).correlation
                    unique[record.key.uuid] = record
                }
                continuation.resume(
                    returning: unique.values.sorted { $0.key.uuid < $1.key.uuid }
                )
            }
            self.store.execute(query)
        }
    }
}

/// Unchecked because `HKHealthStore` is not marked `Sendable`; Apple documents it as
/// thread-safe, and every other property is an immutable value.
public final class HealthKitCategorySource: SampleSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let context: TemporalContext
    private let limit: Int
    private let window: HealthKitQueryWindow

    public init(
        store: HKHealthStore = HKHealthStore(),
        context: TemporalContext,
        limit: Int = SamplePaging.defaultPageLimit,
        window: HealthKitQueryWindow = .unbounded
    ) {
        self.store = store
        self.context = context
        self.limit = limit
        self.window = window
    }

    public func page(metric: MetricID, afterAnchor: Data?) async throws -> SamplePage {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        guard let type = CategoryConversion.categoryType(for: metric) else {
            throw HealthKitSourceError.unknownMetric(metric)
        }
        let anchor = try afterAnchor.flatMap(AnchorCoding.decode)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: window.samplePredicate,
                anchor: anchor,
                limit: limit
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitSourceError.classifiedQueryError(error)
                    )
                    return
                }
                let categories = (samples ?? []).compactMap { sample -> CategoryRecord? in
                    guard let category = sample as? HKCategorySample else { return nil }
                    return CategoryConversion.record(
                        from: category,
                        metric: metric,
                        context: self.context
                    )
                }
                let tombstones = (deleted ?? []).map {
                    SampleConversion.tombstone(from: $0, metric: metric)
                }
                let blob: Data
                do {
                    blob = try newAnchor.map(AnchorCoding.encode) ?? Data()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let latest = categories.compactMap {
                    SampleConversion.parseUTC($0.end)
                }.max() ?? Date(timeIntervalSince1970: 0)
                continuation.resume(
                    returning: SamplePage(
                        samples: [],
                        categories: categories,
                        tombstones: tombstones,
                        metric: metric,
                        anchorBlob: blob,
                        observedThrough: latest,
                        dayContext: self.context
                    )
                )
            }
            self.store.execute(query)
        }
    }
}

/// Unused by selectable metrics. Blood pressure pairing rides on component
/// quantity pages via `HKCorrelationQuery` so the correlation type is never
/// an anchored export cursor (ADR-6).
///
/// Unchecked because `HKHealthStore` is not marked `Sendable`; Apple documents it as
/// thread-safe, and every other property is an immutable value.
public final class HealthKitCorrelationSource: SampleSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let context: TemporalContext
    private let limit: Int
    private let window: HealthKitQueryWindow

    public init(
        store: HKHealthStore = HKHealthStore(),
        context: TemporalContext,
        limit: Int = SamplePaging.defaultPageLimit,
        window: HealthKitQueryWindow = .unbounded
    ) {
        self.store = store
        self.context = context
        self.limit = limit
        self.window = window
    }

    public func page(metric: MetricID, afterAnchor: Data?) async throws -> SamplePage {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        guard let type = CorrelationConversion.correlationType(for: metric) else {
            throw HealthKitSourceError.unknownMetric(metric)
        }
        let anchor = try afterAnchor.flatMap(AnchorCoding.decode)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: window.samplePredicate,
                anchor: anchor,
                limit: limit
            ) { _, samples, deleted, newAnchor, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitSourceError.classifiedQueryError(error)
                    )
                    return
                }
                let converted = (samples ?? []).compactMap {
                    ($0 as? HKCorrelation).map {
                        CorrelationConversion.records(
                            from: $0,
                            metric: metric,
                            context: self.context
                        )
                    }
                }
                let correlations = converted.map(\.correlation)
                let tombstones = (deleted ?? []).map {
                    SampleConversion.tombstone(from: $0, metric: metric)
                }
                let blob: Data
                do {
                    blob = try newAnchor.map(AnchorCoding.encode) ?? Data()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let latest = correlations.compactMap {
                    SampleConversion.parseUTC($0.end)
                }.max() ?? Date(timeIntervalSince1970: 0)
                continuation.resume(
                    returning: SamplePage(
                        samples: [],
                        correlations: correlations,
                        tombstones: tombstones,
                        metric: metric,
                        anchorBlob: blob,
                        observedThrough: latest,
                        dayContext: self.context
                    )
                )
            }
            self.store.execute(query)
        }
    }
}

/// Date-ranged R-08 source. Sweep anchors are throwaway values and never escape this adapter.
///
/// Unchecked because `HKHealthStore` is not marked `Sendable`; Apple documents it as
/// thread-safe, and every other property is an immutable value.
public final class HealthKitDayObservationSource: BoundedDayObservationSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let context: TemporalContext
    private let limit: Int

    public init(store: HKHealthStore = HKHealthStore(), context: TemporalContext, limit: Int = SamplePaging.defaultPageLimit) {
        self.store = store
        self.context = context
        self.limit = limit
    }

    public func availableDayRange(metric: MetricID) async throws -> ClosedRange<String>? {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        let type = try sampleType(for: metric)
        guard let first = try await boundary(type: type, ascending: true) else {
            return nil
        }
        let last = try await boundary(type: type, ascending: false) ?? first
        return context.day(of: first.startDate) ... context.day(of: last.startDate)
    }

    public func samples(metric: MetricID, day: String) async throws -> [SampleRecord] {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        guard let type = SampleConversion.quantityType(for: metric) else {
            throw HealthKitSourceError.unknownMetric(metric)
        }
        return try await readDay(type: type, day: day) { sample in
            guard let quantity = sample as? HKQuantitySample else { return nil }
            return SampleConversion.record(from: quantity, metric: metric, context: self.context)
        }
    }

    /// The category records starting on `day`: Sleep stages and Mindful minutes sessions.
    public func categories(metric: MetricID, day: String) async throws -> [CategoryRecord] {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        guard let type = CategoryConversion.categoryType(for: metric) else {
            throw HealthKitSourceError.unknownMetric(metric)
        }
        return try await readDay(type: type, day: day) { sample in
            guard let category = sample as? HKCategorySample else { return nil }
            return CategoryConversion.record(from: category, metric: metric, context: self.context)
        }
    }

    private func sampleType(for metric: MetricID) throws -> HKSampleType {
        if let type = SampleConversion.quantityType(for: metric) { return type }
        if let type = CategoryConversion.categoryType(for: metric) { return type }
        throw HealthKitSourceError.unknownMetric(metric)
    }

    /// Pages the day's samples with a throwaway anchor and converts each one.
    private func readDay<Record>(
        type: HKSampleType,
        day: String,
        convert: @escaping @Sendable (HKSample) -> Record?
    ) async throws -> [Record] {
        guard let bounds = BucketKey.boundsP1D(day: day, context: context),
              let start = SampleConversion.parseUTC(bounds.bucketStart),
              let end = SampleConversion.parseUTC(bounds.bucketEnd)
        else {
            throw HealthKitSourceError.queryFailed("invalid day")
        }
        let predicate = HKQuery.predicateForSamples(
            withStart: start,
            end: end,
            options: .strictStartDate
        )
        var anchor: HKQueryAnchor?
        var records: [Record] = []
        while true {
            let page = try await queryPage(
                type: type,
                predicate: predicate,
                anchor: anchor,
                convert: convert
            )
            records.append(contentsOf: page.records)
            anchor = page.anchor
            if page.count < limit || page.anchor == nil {
                return records
            }
        }
    }

    private func boundary(
        type: HKSampleType,
        ascending: Bool
    ) async throws -> HKSample? {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type,
                predicate: nil,
                limit: 1,
                sortDescriptors: [
                    NSSortDescriptor(
                        key: HKSampleSortIdentifierStartDate,
                        ascending: ascending
                    ),
                ]
            ) { _, samples, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitSourceError.classifiedQueryError(error)
                    )
                    return
                }
                continuation.resume(returning: samples?.first)
            }
            self.store.execute(query)
        }
    }

    private func queryPage<Record>(
        type: HKSampleType,
        predicate: NSPredicate,
        anchor: HKQueryAnchor?,
        convert: @escaping @Sendable (HKSample) -> Record?
    ) async throws -> (records: [Record], anchor: HKQueryAnchor?, count: Int) {
        try await withCheckedThrowingContinuation { continuation in
            let query = HKAnchoredObjectQuery(
                type: type,
                predicate: predicate,
                anchor: anchor,
                limit: limit
            ) { _, samples, _, newAnchor, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitSourceError.classifiedQueryError(error)
                    )
                    return
                }
                continuation.resume(
                    returning: ((samples ?? []).compactMap(convert), newAnchor, samples?.count ?? 0)
                )
            }
            self.store.execute(query)
        }
    }
}

enum StatisticsConversion {
    static func record(
        metric: MetricID,
        day: String,
        value: Double?,
        context: TemporalContext,
        computedAt: String,
        observedAt: String
    ) -> AggregateRecord? {
        guard let declaration = MetricCatalog.declaration(for: metric),
              declaration.usesHealthKitStatistics,
              let bounds = BucketKey.boundsP1D(day: day, context: context)
        else { return nil }
        let key = BucketKey.render(
            metricWireId: declaration.wireId,
            statistic: AggregateStatistic.sum.rawValue,
            granularity: "P1D",
            bucketStart: bounds.bucketStart,
            timeZoneIdentifier: context.timeZoneIdentifier,
            sourceScope: AggregateSourceScope.all.rawValue
        )
        return AggregateRecord(
            bucketKey: key,
            metric: metric,
            statistic: .sum,
            computation: .healthKitStatisticsCollectionQuery,
            sourceScope: .all,
            granularity: "P1D",
            bucketStart: bounds.bucketStart,
            bucketEnd: bounds.bucketEnd,
            bucketDurationSeconds: bounds.bucketDurationSeconds,
            timeZoneIdentifier: context.timeZoneIdentifier,
            localStart: bounds.localStart,
            value: value,
            unit: declaration.canonicalUnit,
            sampleCount: 0,
            state: .open,
            emitSeq: 1,
            computedAt: computedAt,
            observedAt: observedAt
        )
    }
}

/// Canonical de-duplicated daily totals for the catalogue's R-80 exception list.
///
/// Unchecked because `HKHealthStore` is not marked `Sendable`; Apple documents it as
/// thread-safe, and every other property is an immutable value.
public final class HealthKitStatisticsSource: StatisticsSource, @unchecked Sendable {
    private let store: HKHealthStore
    private let context: TemporalContext

    public init(store: HKHealthStore = HKHealthStore(), context: TemporalContext) {
        self.store = store
        self.context = context
    }

    public func dailyBucket(metric: MetricID, day: String) async throws -> AggregateRecord? {
        guard HealthKitAvailability.isAvailable() else {
            throw HealthKitSourceError.unavailable
        }
        guard let declaration = MetricCatalog.declaration(for: metric),
              declaration.usesHealthKitStatistics,
              let type = SampleConversion.quantityType(for: metric)
        else {
            throw HealthKitSourceError.unknownMetric(metric)
        }
        guard let bounds = BucketKey.boundsP1D(day: day, context: context),
              let start = SampleConversion.parseUTC(bounds.bucketStart),
              let end = SampleConversion.parseUTC(bounds.bucketEnd)
        else {
            throw HealthKitSourceError.queryFailed("invalid day")
        }
        let value = try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Double?, Error>) in
            let interval = DateComponents(day: 1)
            let query = HKStatisticsCollectionQuery(
                quantityType: type,
                quantitySamplePredicate: HKQuery.predicateForSamples(
                    withStart: start,
                    end: end,
                    options: .strictStartDate
                ),
                options: .cumulativeSum,
                anchorDate: start,
                intervalComponents: interval
            )
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    continuation.resume(
                        throwing: HealthKitSourceError.classifiedQueryError(error)
                    )
                    return
                }
                let statistic = collection?.statistics().first
                let quantity = statistic?.sumQuantity()
                let raw = quantity?.doubleValue(for: SampleConversion.unit(for: metric))
                continuation.resume(
                    returning: raw.map { SampleConversion.canonicalValue($0, metric: metric) }
                )
            }
            self.store.execute(query)
        }
        let now = SampleConversion.formatUTC(Date())
        return StatisticsConversion.record(
            metric: declaration.id,
            day: day,
            value: value,
            context: context,
            computedAt: now,
            observedAt: now
        )
    }
}

/// R-70: time a single anchored page. Call from a device build with a populated store.
public enum HealthKitThroughput {
    public static func measure(
        source: HealthKitSampleSource,
        metric: MetricID,
        afterAnchor: Data? = nil
    ) async throws -> ThroughputSample {
        let started = ContinuousClock.now
        let page = try await source.page(metric: metric, afterAnchor: afterAnchor)
        let elapsed = started.duration(to: ContinuousClock.now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let count = page.samples.count
        return ThroughputSample(
            samples: count,
            seconds: seconds,
            samplesPerSecond: seconds > 0 ? Double(count) / seconds : 0
        )
    }
}

public struct ThroughputSample: Sendable {
    public var samples: Int
    public var seconds: Double
    public var samplesPerSecond: Double
}
#endif
